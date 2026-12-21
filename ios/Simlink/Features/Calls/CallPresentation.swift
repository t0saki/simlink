import SimlinkCalls
import SimlinkCore
import SwiftUI
import UIKit

extension View {
    /// 通话界面：有通话时全屏显示（来电 / 去电 / 通话中 / 已结束），
    /// 收起后（`AppNavigation.isCallMinimized`）在顶部显示"返回通话"条。
    /// 去电被前置检查拦下时的说明（`AppNavigation.callStartIssue`）也从这里弹出。
    ///
    /// 挂在 `MainTabView` 上，环境里有 `Session`、`AppNavigation`、`PeerDirectory`。
    func callPresentation() -> some View {
        modifier(CallPresentationModifier())
    }
}

/// 来电振铃时要不要由 app 自己画全屏界面。
///
/// 用 CallKit 时系统负责振铃和锁屏接听，app 内再画一个振铃界面就成了两套界面同时响，
/// 所以只在接听之后显示通话界面。模拟器上没有 CallKit（`InAppCallUI`），振铃界面只能自己画。
enum InAppCallScreenPolicy {
    static var showsIncomingRinging: Bool { !CallUIMode.usesCallKit }

    static func showsScreen(for call: CallSession) -> Bool {
        call.phase != .incomingRinging || showsIncomingRinging
    }
}

/// 通话时屏幕的行为：贴耳熄屏、常亮。判定是纯函数。
nonisolated struct CallDeviceBehavior: Equatable {
    var proximity = false
    var keepsAwake = false

    static let idle = CallDeviceBehavior()

    /// 贴耳熄屏：和系统电话一致，听筒出声的去电、接通中、通话中都开，界面收起时也开；振铃中的来电不开（要看屏幕接听）。
    static func usesProximitySensor(call: CallSession?, output: AudioOutputKind) -> Bool {
        guard let call, output == .receiver else { return false }
        switch call.phase {
        case .dialing, .remoteRinging, .connecting, .active: return true
        case .incomingRinging, .ended: return false
        }
    }

    /// 屏幕常亮：全屏通话界面开着时。收起后让屏幕照常自动锁定。
    static func keepsScreenAwake(call: CallSession?, showsFullScreen: Bool) -> Bool {
        guard let call, call.isLive else { return false }
        return showsFullScreen
    }
}

private struct CallPresentationModifier: ViewModifier {
    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory
    @Environment(\.scenePhase) private var scenePhase

    /// 通话窗口的持有者。窗口挂在 window scene 上，折叠/展开只会改变它的尺寸，不会重建。
    @State private var overlay = CallOverlayWindow()

    private var current: CallSession? { session.calls.current }

    private var showsFullScreen: Bool {
        guard let current else { return false }
        return !navigation.isCallMinimized && InAppCallScreenPolicy.showsScreen(for: current)
    }

    private var overlayDemand: OverlayDemand {
        OverlayDemand(callScreen: showsFullScreen, alert: navigation.callStartIssue != nil)
    }

    private var deviceBehavior: CallDeviceBehavior {
        CallDeviceBehavior(
            proximity: CallDeviceBehavior.usesProximitySensor(call: current, output: session.audio.output),
            keepsAwake: CallDeviceBehavior.keepsScreenAwake(call: current, showsFullScreen: showsFullScreen)
        )
    }

    func body(content: Content) -> some View {
        // 用 VStack 而不是 safeAreaInset：TabView 里各页的导航栏不理会外层追加的安全区，大标题会被条盖住。
        VStack(spacing: 0) {
            if let current, navigation.isCallMinimized {
                ReturnToCallBar(call: current)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            content
        }
        .animation(.snappy, value: current == nil || !navigation.isCallMinimized)
        .onAppear {
            overlay.prepare(
                CallOverlayRoot(model: overlay.model)
                    .environment(session)
                    .environment(navigation)
                    .environment(directory)
            )
            // 不依赖修饰符的执行顺序：onChange(initial:) 要是先于这里执行，那时还建不了窗口，
            // 而需求不再变化就不会再调 update（VoIP 冷启动、锁屏接听后才打开 app）。重复调用是空操作。
            overlay.update(overlayDemand)
        }
        .onDisappear {
            overlay.tearDown()
            // 会话销毁（解除配对）时这个视图会消失：不能把熄屏、常亮留在通话之外。
            Self.apply(.idle)
        }
        .onChange(of: deviceBehavior, initial: true) { _, behavior in
            Self.apply(behavior)
        }
        .onChange(of: current?.id, initial: true) { _, _ in
            // 新的一通（或通话结束清空）都从全屏开始。
            navigation.isCallMinimized = false
            navigation.isInCallKeypadShown = false
        }
        .onChange(of: overlayDemand, initial: true) { _, demand in
            overlay.update(demand)
        }
        .onChange(of: scenePhase) { _, phase in
            // 回到前台时按当前需求再对一次：之前没有可用的 window scene 而没建成的窗口，这时补上。
            if phase == .active { overlay.update(overlayDemand) }
        }
    }
}

extension CallPresentationModifier {
    fileprivate static func apply(_ behavior: CallDeviceBehavior) {
        if UIDevice.current.isProximityMonitoringEnabled != behavior.proximity {
            UIDevice.current.isProximityMonitoringEnabled = behavior.proximity
        }
        if UIApplication.shared.isIdleTimerDisabled != behavior.keepsAwake {
            UIApplication.shared.isIdleTimerDisabled = behavior.keepsAwake
        }
    }
}

struct OverlayDemand: Equatable {
    var callScreen: Bool
    var alert: Bool
    var isEmpty: Bool { !callScreen && !alert }
}

// MARK: - 通话窗口

/// 通话界面所在的独立窗口，盖在主窗口的一切之上（包括 sheet 和 alert）。
///
/// 用窗口而不是 `fullScreenCover`：来电可能发生在任何 sheet 打开时，从根视图再 present 会失败；
/// 通话界面固定深色，独立窗口才能让状态栏跟着变白而不影响 app 其余部分。以后接 CallKit 时系统界面也是这样盖在上面。
@MainActor
final class CallOverlayWindow {
    @Observable
    final class Model {
        /// 窗口已经显示。alert 要等它为 true 才弹，否则会挂在隐藏的窗口上弹不出来。
        var isWindowShown = false
    }

    let model = Model()

    private var window: UIWindow?
    private var makeRoot: (() -> AnyView)?
    private weak var mainWindow: UIWindow?
    private var hideTask: Task<Void, Never>?

    func prepare(_ root: some View) {
        makeRoot = { AnyView(root) }
    }

    func update(_ demand: OverlayDemand) {
        if demand.isEmpty {
            scheduleHide()
        } else {
            show(darkAppearance: demand.callScreen)
        }
    }

    func tearDown() {
        hideTask?.cancel()
        window?.isHidden = true
        window = nil
        model.isWindowShown = false
        mainWindow?.makeKey()
    }

    private func show(darkAppearance: Bool) {
        hideTask?.cancel()
        hideTask = nil
        guard let window = window ?? makeWindow() else { return }
        window.overrideUserInterfaceStyle = darkAppearance ? .dark : .unspecified
        window.rootViewController?.setNeedsStatusBarAppearanceUpdate()
        if window.isHidden {
            // 收起键盘：键盘窗口在所有 app 窗口之上，会盖住通话按钮。
            mainWindow?.endEditing(true)
            window.isHidden = false
            window.makeKey()
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
        model.isWindowShown = true
    }

    /// 等收起动画放完再隐藏窗口。
    private func scheduleHide() {
        guard let window, !window.isHidden, hideTask == nil else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self else { return }
            self.hideTask = nil
            self.model.isWindowShown = false
            window.isHidden = true
            window.overrideUserInterfaceStyle = .unspecified
            self.mainWindow?.makeKey()
        }
    }

    private func makeWindow() -> UIWindow? {
        guard let makeRoot, let scene = Self.windowScene() else { return nil }
        mainWindow = scene.windows.first { $0.windowLevel == .normal }
        let host = UIHostingController(rootView: makeRoot())
        host.view.backgroundColor = .clear
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .normal + 10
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

/// 通话窗口的根视图：通话界面 + 去电被拦下的说明。
private struct CallOverlayRoot: View {
    let model: CallOverlayWindow.Model

    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.openURL) private var openURL

    private var visibleCall: CallSession? {
        guard let call = session.calls.current, !navigation.isCallMinimized,
              InAppCallScreenPolicy.showsScreen(for: call) else { return nil }
        return call
    }

    var body: some View {
        ZStack {
            if let call = visibleCall {
                CallScreen(call: call)
                    .transition(.move(edge: .bottom))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.smooth(duration: 0.35), value: visibleCall == nil)
        .alert(
            navigation.callStartIssue?.title ?? "",
            isPresented: Binding(
                get: { navigation.callStartIssue != nil && model.isWindowShown },
                set: { if !$0 { navigation.callStartIssue = nil } }
            ),
            presenting: navigation.callStartIssue
        ) { issue in
            if let url = issue.systemDialURL {
                Button("经网关拨打") { insist(issue) }
                Button("用系统电话拨打") { openURL(url) }
                Button("取消", role: .cancel) {}
            } else if issue.error.isOverridable {
                Button("仍然呼叫") { insist(issue) }
                Button("取消", role: .cancel) {}
            } else {
                Button("好", role: .cancel) {}
            }
        } message: { issue in
            Text(issue.message)
        }
    }

    /// 等这个 alert 收起（会清掉 `callStartIssue`）之后再拨，下一项检查的说明才弹得出来。
    private func insist(_ issue: CallStartIssue) {
        Task { @MainActor in
            await Task.yield()
            navigation.insistOnCall(issue, in: session)
        }
    }
}

// MARK: - "返回通话"条

/// 通话界面收起后显示在顶部的绿色条，点一下回到全屏。
private struct ReturnToCallBar: View {
    let call: CallSession

    @Environment(AppNavigation.self) private var navigation

    var body: some View {
        Button {
            navigation.isCallMinimized = false
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "phone.fill")
                    .imageScale(.small)
                Text("返回通话")
                Text("·")
                CallStatusText(call: call)
            }
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(call.isLive ? Color.green : Color.gray, in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .accessibilityLabel("返回通话")
        .accessibilityValue(CallStatusText.spokenStatus(call))
    }
}

/// 通话状态文字：通话中按秒走的计时，其余是阶段说明。
struct CallStatusText: View {
    let call: CallSession

    var body: some View {
        if call.phase == .active, let connectedAt = call.connectedAt {
            // 从接通时间起算，每秒按墙上时间重算，不自己累加。
            TimelineView(.periodic(from: connectedAt, by: 1)) { context in
                Text(AppFormat.callClock(context.date.timeIntervalSince(connectedAt)))
                    .monospacedDigit()
            }
        } else {
            Text(Self.text(for: call))
                .monospacedDigit()
        }
    }

    static func text(for call: CallSession, in language: AppLanguage = .current) -> String {
        switch call.phase {
        // 振铃在通话界面上是一个还在进行的阶段，和"正在呼叫…"一样带省略号；其余阶段沿用包里的叫法。
        case .remoteRinging: localized("对方振铃中…", in: language)
        case .ended(let reason):
            if let duration = call.duration(), duration >= 1 {
                "\(reason.displayText(in: language)) · \(AppFormat.callClock(duration))"
            } else {
                reason.displayText(in: language)
            }
        case .incomingRinging, .connecting, .dialing, .active: call.phase.displayText(in: language)
        }
    }

    static func spokenStatus(_ call: CallSession, in language: AppLanguage = .current) -> String {
        if call.phase == .active, let duration = call.duration() {
            return localized("通话中，\(AppFormat.callDuration(duration, in: language))", in: language)
        }
        return text(for: call, in: language)
    }
}
