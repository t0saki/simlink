import SimlinkCalls
import SimlinkCore
import SwiftUI
import UIKit

/// 全屏通话界面。固定深色背景（系统电话的惯例），内容限宽居中，按钮直径随屏幕大小缩放。
///
/// 只读 `CallSession` 快照，所有操作走 `session.calls`；界面自己不存通话状态，
/// 折叠/展开或窗口重建后看到的仍是同一通电话的同一个阶段。
/// 贴耳熄屏和屏幕常亮由 `CallPresentationModifier` 管（界面收起时也要贴耳熄屏）。
struct CallScreen: View {
    let call: CallSession

    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var calls: CallManager { session.calls }

    /// 按键音键盘只在通话中可用。
    private var showsKeypad: Bool {
        navigation.isInCallKeypadShown && call.phase == .active
    }

    var body: some View {
        GeometryReader { proxy in
            let d = Self.diameter(for: proxy.size, showsKeypad: showsKeypad)
            VStack(spacing: 0) {
                topBar
                    .frame(height: 44)
                    .padding(.top, 8)
                // 横屏、矮屏、大字号放不下时只让中间滚动，挂断 / 接听 / 拒接那一行始终钉在底部。
                GeometryReader { middle in
                    ScrollView {
                        VStack(spacing: 0) {
                            Spacer(minLength: 4)
                            header(compact: showsKeypad || proxy.size.height < 560 || dynamicTypeSize.isAccessibilitySize)
                            Spacer(minLength: 12)
                            controls(diameter: d)
                                .padding(.bottom, d * 0.3)
                        }
                        // 开关按钮的标题比圆宽，一排可能比可用宽度还宽；ScrollView 的内容靠左放，
                        // 不定宽的话多出来的全溢到右边，整块偏离挂断按钮所在的中线。定宽后溢出左右各一半。
                        .frame(width: middle.size.width)
                        .frame(minHeight: middle.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                }
                bottomRow(diameter: d)
            }
            // 宽屏、高屏上内容限宽限高居中，不让按钮和名字被拉到两头。
            .frame(maxWidth: 440, maxHeight: 820)
            .padding(.horizontal, 24)
            .padding(.bottom, proxy.size.height < 420 ? 8 : 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(.white)
        .background {
            LinearGradient(
                colors: [Color(white: 0.16), Color(white: 0.05)],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()
        }
        .environment(\.colorScheme, .dark)
        .sensoryFeedback(trigger: call.phase) { _, new in
            switch new {
            case .active: .success
            case .ended: .impact(weight: .medium)
            default: nil
            }
        }
        .accessibilityAddTraits(.isModal)
    }

    /// 大圆按钮直径：系统电话约 78pt；Duo 外屏、横屏这类矮屏缩小，宽屏不再放大。
    /// 按键音键盘有 4 行键加挂断行，比一行开关高得多，单独估高度。下限 44 是最小可点尺寸，再放不下就靠中间滚动。
    static func diameter(for size: CGSize, showsKeypad: Bool = false) -> CGFloat {
        let byWidth = (min(size.width, 440) - 48) / 3.8
        let byHeight = showsKeypad ? (size.height - 206) / 5.9 : (size.height - 190) / 6.4
        return max(44, min(78, byWidth, byHeight))
    }

    // MARK: - 顶部

    private var topBar: some View {
        HStack {
            if call.isLive, call.phase != .incomingRinging {
                Button {
                    navigation.isCallMinimized = true
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.14), in: .circle)
                }
                .buttonStyle(RoundKeyButtonStyle())
                .accessibilityLabel("收起通话界面")
                .accessibilityHint("通话继续，可以去看信息")
            }
            Spacer()
            if call.phase == .active {
                CallRecordButton(callID: call.id)
            }
        }
    }

    // MARK: - 对方信息

    private var name: String {
        guard let peer = call.peer else { return localized("正在获取号码…") }
        return directory.displayName(for: peer)
    }

    /// 有联系人姓名时显示号码。
    private var number: String? {
        guard let peer = call.peer, directory.contactName(for: peer) != nil else { return nil }
        return Peer(peer).displayNumber
    }

    @ViewBuilder
    private func header(compact: Bool) -> some View {
        VStack(spacing: compact ? 4 : 10) {
            if showsKeypad, !call.dtmfDigits.isEmpty {
                Text(call.dtmfDigits)
                    .font(.system(size: 34, weight: .regular))
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.head)
                    .minimumScaleFactor(0.5)
                    .accessibilityLabel("已按")
                    .accessibilityValue(CodeChip.spelledOut(call.dtmfDigits))
                Text(name)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            } else {
                if !compact, let peer = call.peer {
                    PeerAvatar(peer: peer, size: 80)
                        .padding(.bottom, 4)
                }
                Text(name)
                    .font(compact ? .title.weight(.medium) : .largeTitle.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                if let number {
                    Text(number)
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
            }
            CallStatusText(call: call)
                .font(.title3)
                .foregroundStyle(statusColor)
                // 失败原因可能很长（英文尤其）：居中换行，最多三行，再长就缩小字号。
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.8)
                .contentTransition(.opacity)
                .accessibilityLabel("状态")
                .accessibilityValue(CallStatusText.spokenStatus(call))
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }

    private var statusColor: Color {
        if case .ended(let reason) = call.phase {
            switch reason {
            case .failed, .remoteBusy, .missed, .noAnswer: return .red
            default: return .white.opacity(0.7)
            }
        }
        return .white.opacity(0.7)
    }

    // MARK: - 控制按钮

    @ViewBuilder
    private func controls(diameter d: CGFloat) -> some View {
        switch call.phase {
        case .ended where call.direction == .outgoing || call.connectedAt != nil:
            // 结束后保留一行变灰的按钮，避免版面在最后 1.5 秒里跳动。
            toggleRow(diameter: d)
                .disabled(true)
                .opacity(0.35)
        case .dialing, .remoteRinging, .active:
            if showsKeypad {
                DialPadGrid(diameter: d) { digit in
                    calls.sendDTMF(digit)
                }
            } else {
                toggleRow(diameter: d)
            }
        case .incomingRinging, .connecting, .ended:
            EmptyView()
        }
    }

    private func toggleRow(diameter d: CGFloat) -> some View {
        HStack(spacing: d * 0.4) {
            CallToggleButton(
                title: "静音", systemImage: "mic.slash.fill", diameter: d, isOn: call.isMuted
            ) { calls.setMuted(!call.isMuted) }
            CallToggleButton(
                title: "拨号键盘", systemImage: "circle.grid.3x3.fill", diameter: d, isOn: false, isToggle: false
            ) { navigation.isInCallKeypadShown = true }
            .disabled(call.phase != .active)
            CallToggleButton(
                title: "扬声器", systemImage: "speaker.wave.2.fill", diameter: d, isOn: call.isSpeakerOn
            ) { calls.setSpeaker(!call.isSpeakerOn) }
        }
    }

    @ViewBuilder
    private func bottomRow(diameter d: CGFloat) -> some View {
        switch call.phase {
        case .incomingRinging:
            HStack {
                CallActionButton(title: "拒接", systemImage: "phone.down.fill", color: .red, diameter: d) {
                    Haptics.impact(.medium)
                    calls.decline()
                }
                Spacer(minLength: d * 0.6)
                CallActionButton(title: "接听", systemImage: "phone.fill", color: .green, diameter: d) {
                    Haptics.impact(.medium)
                    calls.answer()
                }
            }
            .padding(.horizontal, d * 0.15)
        case .ended:
            // 占位保持布局不跳；按钮已经没有意义。
            CallActionButton(title: "挂断", systemImage: "phone.down.fill", color: .red, diameter: d) {}
                .disabled(true)
                .opacity(0.35)
        default:
            HStack(alignment: .top, spacing: d * 0.4) {
                Color.clear.frame(width: d, height: 1)
                CallActionButton(title: "挂断", systemImage: "phone.down.fill", color: .red, diameter: d) {
                    Haptics.impact(.medium)
                    calls.hangUp()
                }
                if showsKeypad {
                    // 按钮宽度固定为圆的直径，大字号时缩小字而不是截成省略号。
                    Button("隐藏") { navigation.isInCallKeypadShown = false }
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .frame(width: d, height: d)
                        .accessibilityLabel("隐藏拨号键盘")
                } else {
                    Color.clear.frame(width: d, height: 1)
                }
            }
        }
    }
}

/// 顶部右侧的录音开关：没在录是"录音"胶囊，录音中是红点 +"录音中"，再点暂停。
private struct CallRecordButton: View {
    let callID: String

    /// 这里的"录音"是动作（英文 Record），通话详情里的节标题"录音"是名词（Recording）。
    /// 同一句中文要两种英文，按钮用单独的 key，中文写在 catalog 的 zh-Hans 里。
    private static let title = LocalizedStringResource("CALL_RECORD_BUTTON", defaultValue: "录音")

    @Environment(Session.self) private var session
    @State private var isShowingPermissionAlert = false

    private var isOn: Bool { session.recorder.isOn(for: callID) }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                if isOn {
                    Circle()
                        .fill(.red)
                        .frame(width: 10, height: 10)
                    Text("录音中")
                } else {
                    Image(systemName: "record.circle")
                    Text(Self.title)
                }
            }
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(.white.opacity(isOn ? 0.24 : 0.14), in: .capsule)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: isOn)
        .accessibilityLabel(Text(Self.title))
        .accessibilityValue(isOn ? "正在录音" : "未录音")
        .accessibilityHint(isOn ? "轻点两下暂停录音" : "轻点两下开始录音")
        .alert("没有麦克风权限", isPresented: $isShowingPermissionAlert) {
            Button("去系统设置") {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("在系统设置里允许 Simlink 使用麦克风后才能录音。")
        }
    }

    private func toggle() {
        let recorder = session.recorder
        if isOn {
            recorder.pause()
            return
        }
        Task {
            if await recorder.start(callID: callID) == .microphoneDenied {
                isShowingPermissionAlert = true
            }
        }
    }
}

/// 接听 / 拒接 / 挂断：实心彩色大圆按钮，文字在下方。
private struct CallActionButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    let color: Color
    let diameter: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: diameter * 0.4))
                    .foregroundStyle(.white)
                    .frame(width: diameter, height: diameter)
                    .background(color, in: .circle)
                Text(title)
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            }
        }
        .buttonStyle(RoundKeyButtonStyle())
        .accessibilityLabel(title)
    }
}

/// 静音 / 拨号键盘 / 扬声器：半透明圆按钮，打开时变成白底黑图标。
private struct CallToggleButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    let diameter: CGFloat
    let isOn: Bool
    /// 静音、扬声器是开关；拨号键盘只是打开一个面板。
    var isToggle = true
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: diameter * 0.36))
                    .foregroundStyle(isOn ? .black : .white)
                    .frame(width: diameter, height: diameter)
                    .background(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.16)), in: .circle)
                // 大字号下三列标题会比屏幕还宽：限宽、最多两行、可缩小，字号封顶。
                Text(title)
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    .frame(width: diameter * 1.35)
            }
        }
        .buttonStyle(RoundKeyButtonStyle())
        .opacity(isEnabled ? 1 : 0.4)
        .sensoryFeedback(.selection, trigger: isOn)
        .accessibilityLabel(title)
        .accessibilityValue(isToggle ? (isOn ? "开" : "关") : "")
    }
}
