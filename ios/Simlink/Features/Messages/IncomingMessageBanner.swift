import Observation
import SimlinkCalls
import SimlinkCore
import SimlinkStore
import SwiftUI
import UIKit
import os

extension View {
    /// 用户在别的界面（别的会话、电话、设置）时，新短信 / 验证码从顶部弹出横幅，点一下跳到会话，验证码可直接复制。
    ///
    /// 挂在 `MainTabView` 上，环境里有 `Session`、`AppNavigation`、`PeerDirectory`。
    /// 横幅画在单独的透传窗口里，拨号盘、选择文本这些 sheet 打开时也看得见。
    func incomingMessageBanner() -> some View {
        modifier(IncomingMessageBannerModifier())
    }
}

private struct IncomingMessageBannerModifier: ViewModifier {
    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory
    @Environment(\.scenePhase) private var scenePhase

    /// 横幅的调度器只服务这一个 Session，随 MainTabView 一起重建。
    @State private var center = IncomingBannerCenter()
    @State private var overlay = BannerOverlayWindow()

    /// 全屏通话界面在时不出横幅，免得挡住接听 / 挂断。
    private var isCallFullScreen: Bool {
        navigation.isCallCoveringScreen(in: session)
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                overlay.prepare(
                    BannerOverlayRoot(center: center, hitArea: overlay.hitArea)
                        .environment(navigation)
                        .environment(directory)
                )
            }
            .onDisappear { overlay.tearDown() }
            .onChange(of: center.isVisible, initial: true) { _, visible in
                overlay.setVisible(visible)
            }
            .task(id: ObjectIdentifier(session)) {
                let directory = directory
                await center.run(database: session.database, navigation: navigation) {
                    directory.displayName(for: $0)
                }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                center.setActive(phase == .active)
            }
            // 全屏通话期间到的信息先压着，通话界面收起或结束后再弹（并从那时开始计时），验证码不会错过。
            .onChange(of: isCallFullScreen, initial: true) { _, fullScreen in
                center.isSuppressed = fullScreen
            }
            .onChange(of: navigation.selectedThread) { _, peer in
                // 用户自己打开了横幅里的会话：横幅没用了。
                if let peer, center.current?.peer == peer { center.dismiss() }
            }
    }
}

/// 决定什么时候弹横幅。
@MainActor
@Observable
final class IncomingBannerCenter {
    struct Banner: Identifiable, Equatable {
        let id: String
        let peer: PeerID
        let body: String
        let date: Date
        let code: VerificationCode?
    }

    private(set) var current: Banner?

    /// 全屏通话界面在上面：横幅不显示，也先不开始倒计时。
    var isSuppressed = false {
        didSet {
            guard oldValue != isSuppressed, current != nil else { return }
            if isSuppressed { dismissTask?.cancel() } else { scheduleDismiss() }
        }
    }

    /// 横幅此刻是否该画出来。
    var isVisible: Bool { current != nil && !isSuppressed }

    /// app 在前台（scenePhase == .active）。后台时交给系统通知。
    @ObservationIgnored private(set) var isActive = true
    /// 这一次回到前台的时间。在这之前收到、回前台后才补同步进来的信息不弹。
    @ObservationIgnored private(set) var activeSince = Date()
    @ObservationIgnored private var seen: Set<String> = []
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private let isVoiceOverRunning: () -> Bool

    /// 来信时间离现在超过这么久就不弹。
    nonisolated static let freshness: TimeInterval = 60
    /// 回前台之前多久以内收到的仍算"这次前台期间"，容忍网关和手机的时钟差。
    nonisolated static let foregroundSlack: TimeInterval = 10

    init(isVoiceOverRunning: @escaping () -> Bool = { UIAccessibility.isVoiceOverRunning }) {
        self.isVoiceOverRunning = isVoiceOverRunning
    }

    /// 这条来信够不够新、值不值得弹横幅：离现在不超过 `freshness`，而且是这次回到前台之后才收到的。
    nonisolated static func isFresh(_ date: Date, now: Date, activeSince: Date) -> Bool {
        now.timeIntervalSince(date) < freshness && date.timeIntervalSince(activeSince) > -foregroundSlack
    }

    func setActive(_ active: Bool, now: Date = Date()) {
        guard active != isActive else { return }
        isActive = active
        if active {
            activeSince = now
        } else {
            dismiss()
        }
    }

    func run(
        database: AppDatabase, navigation: AppNavigation,
        displayName: @escaping (PeerID) -> String
    ) async {
        var isFirst = true
        do {
            for try await threads in database.observeThreads() {
                // 第一次拿到的是库里已有的，作为基线。
                let lastMessages = threads.map(\.lastMessage)
                if isFirst {
                    isFirst = false
                    seen.formUnion(lastMessages.map(\.id))
                    continue
                }
                receive(lastMessages, navigation: navigation, displayName: displayName)
            }
        } catch is CancellationError {
        } catch {
            AppLog.app.error("横幅观察中断：\(String(describing: error), privacy: .public)")
        }
    }

    /// 处理一次会话列表的更新（各会话的最后一条）。
    func receive(
        _ lastMessages: [Message], navigation: AppNavigation, now: Date = Date(),
        displayName: (PeerID) -> String
    ) {
        defer { seen.formUnion(lastMessages.map(\.id)) }
        let fresh = lastMessages.filter {
            $0.isIncoming && !$0.isRead && !seen.contains($0.id)
                && Self.isFresh($0.date, now: now, activeSince: activeSince)
        }
        guard let newest = fresh.max(by: { $0.timestamp < $1.timestamp }) else { return }
        guard isActive, !navigation.isShowingThread(newest.peer) else { return }
        show(newest, name: displayName(newest.peer))
    }

    func show(_ message: Message, name: String) {
        let code = VerificationCode.detect(in: message.body)
        current = Banner(id: message.id, peer: message.peer, body: message.body, date: message.date, code: code)
        AccessibilityNotification.Announcement(Self.announcement(name: name, body: message.body, code: code)).post()
        dismissTask?.cancel()
        if !isSuppressed { scheduleDismiss() }
    }

    /// VoiceOver 播报：谁发来的，加上内容摘要；有验证码时直接逐位读码。
    static func announcement(
        name: String, body: String, code: VerificationCode?, in language: AppLanguage = .current
    ) -> String {
        if let code {
            let digits = CodeChip.spelledOut(code.code)
            // 两种码各写一整句：英文里"a verification code"不能直接套用标签的叫法。
            return switch code.kind {
            case .verification: localized("\(name)发来验证码：\(digits)", in: language)
            case .pickup: localized("\(name)发来取件码：\(digits)", in: language)
            }
        }
        let summary = body.replacingOccurrences(of: "\n", with: " ")
        let excerpt = summary.count > 60 ? String(summary.prefix(60)) + "…" : summary
        return localized("\(name)发来新信息：\(excerpt)", in: language)
    }

    private func scheduleDismiss() {
        dismissTask?.cancel()
        // VoiceOver 用户要先把焦点移过来才能操作，不自动消失，由"关闭"或打开对话收掉。
        guard !isVoiceOverRunning() else { return }
        // 有验证码的多留一会儿，够时间看清、复制。
        let duration: Duration = current?.code == nil ? .seconds(5) : .seconds(8)
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.current = nil
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        current = nil
    }
}

// MARK: - 透传窗口

/// 横幅所在的独立窗口：层级高于主窗口（所以盖得住 sheet），低于通话窗口（`.normal + 10`）。
/// 只有横幅本身接收触摸，其余位置的点按穿透到下面的 app。
@MainActor
final class BannerOverlayWindow {
    /// 横幅在窗口里的区域，命中测试用。只在布局时写，不需要观察。
    final class HitArea {
        var rect: CGRect = .zero
    }

    let hitArea = HitArea()

    private var window: PassthroughWindow?
    private var makeRoot: (() -> AnyView)?
    private var hideTask: Task<Void, Never>?

    func prepare(_ root: some View) {
        makeRoot = { AnyView(root) }
    }

    func setVisible(_ visible: Bool) {
        if visible {
            hideTask?.cancel()
            hideTask = nil
            (window ?? makeWindow())?.isHidden = false
        } else {
            scheduleHide()
        }
    }

    func tearDown() {
        hideTask?.cancel()
        window?.isHidden = true
        window = nil
    }

    /// 等收起动画放完再隐藏窗口。
    private func scheduleHide() {
        guard let window, !window.isHidden, hideTask == nil else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self else { return }
            self.hideTask = nil
            window.isHidden = true
            self.hitArea.rect = .zero
        }
    }

    private func makeWindow() -> PassthroughWindow? {
        guard let makeRoot, let scene = Self.windowScene() else { return nil }
        let host = UIHostingController(rootView: makeRoot())
        host.view.backgroundColor = .clear
        let window = PassthroughWindow(windowScene: scene)
        let hitArea = hitArea
        window.hitRect = { hitArea.rect }
        window.windowLevel = .normal + 5
        window.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = true
        self.window = window
        return window
    }

    private static func windowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}

/// 只在横幅区域内接收触摸的窗口。不做 key window，键盘和焦点留在主窗口。
private final class PassthroughWindow: UIWindow {
    var hitRect: () -> CGRect = { .zero }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard hitRect().contains(point) else { return nil }
        return super.hitTest(point, with: event)
    }
}

/// 透传窗口的根视图。
private struct BannerOverlayRoot: View {
    let center: IncomingBannerCenter
    let hitArea: BannerOverlayWindow.HitArea

    @Environment(AppNavigation.self) private var navigation

    var body: some View {
        VStack(spacing: 0) {
            if center.isVisible, let banner = center.current {
                IncomingBannerView(
                    banner: banner,
                    onOpen: {
                        center.dismiss()
                        MessagesUIState.shared.selectingText = nil
                        navigation.openThread(banner.peer)
                    },
                    onDismiss: { center.dismiss() }
                )
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .frame(maxWidth: 560)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { hitArea.rect = $0 }
                .id(banner.id)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(duration: 0.35), value: center.isVisible ? center.current?.id : nil)
    }
}

private struct IncomingBannerView: View {
    let banner: IncomingBannerCenter.Banner
    var onOpen: () -> Void
    var onDismiss: () -> Void

    @Environment(PeerDirectory.self) private var directory
    @GestureState private var dragOffset: CGFloat = 0
    @State private var copied = false
    /// 与 `PeerAvatar(size: 40)` 同样缩放，验证码那一行和正文左对齐。
    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 40

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            summary
            if let code = banner.code {
                codeRow(code)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .contentShape(.rect(cornerRadius: 26))
        .offset(y: min(0, dragOffset))
        .onTapGesture(perform: onOpen)
        .gesture(dismissDrag)
    }

    /// 名字、时间、正文、验证码合成一个可聚焦的元素，打开 / 复制 / 关闭都挂在它上面。
    private var summary: some View {
        HStack(alignment: .center, spacing: 12) {
            PeerAvatar(peer: banner.peer, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(directory.displayName(for: banner.peer))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(AppFormat.listTimestamp(banner.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(banner.body)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(banner.code == nil ? 2 : 1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("轻点两下打开对话")
        .accessibilityIdentifier("incomingBanner")
        .accessibilityAction { onOpen() }
        .accessibilityAction(named: "打开对话", onOpen)
        .accessibilityActions {
            if let code = banner.code {
                Button("复制\(code.kind.label)") { copy(code) }
            }
        }
        .accessibilityAction(named: "关闭", onDismiss)
    }

    private func codeRow(_ code: VerificationCode) -> some View {
        HStack(spacing: 8) {
            Text(code.code)
                .font(.title2.weight(.bold))
                .monospacedDigit()
                .accessibilityHidden(true)
            Spacer(minLength: 4)
            Button(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc") {
                copy(code)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(copied ? .green : .accentColor)
            .accessibilityLabel(copied ? "已复制\(code.kind.label)" : "复制\(code.kind.label)")
        }
        .padding(.leading, avatarSize + 12)
    }

    private var dismissDrag: some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($dragOffset) { value, state, _ in state = value.translation.height }
            .onEnded { value in
                if value.translation.height < -24 || value.predictedEndTranslation.height < -60 { onDismiss() }
            }
    }

    private func copy(_ code: VerificationCode) {
        ThreadRow.copy(code)
        copied = true
    }

    private var accessibilityText: String {
        var parts = [directory.displayName(for: banner.peer), localized("新信息"), banner.body]
        if let code = banner.code { parts.append("\(code.kind.label) \(CodeChip.spelledOut(code.code))") }
        parts.append(AppFormat.listTimestamp(banner.date))
        return spokenList(parts)
    }
}
