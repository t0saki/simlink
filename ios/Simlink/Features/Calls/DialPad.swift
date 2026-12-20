import SimlinkCalls
import SimlinkCore
import SwiftUI

/// 拨号盘输入的格式化：边输边分组，手机号 3-4-4，带区号的固话"区号 + 4-4"。纯函数。
nonisolated enum DialFormat {
    /// 拨号盘最多接受的字符数。
    static let maxLength = 24

    /// 粘贴进来的文字只取第一个号码（分机、第二个号码、日期都不要），只留拨号字符。
    static func sanitize(_ raw: String) -> String {
        String(DialInput.firstNumber(in: raw).prefix(maxLength))
    }

    static func display(_ raw: String) -> String {
        if raw.contains("*") || raw.contains("#") { return raw }
        if raw.hasPrefix("+86") {
            let rest = String(raw.dropFirst(3))
            return rest.isEmpty ? "+86" : "+86 " + national(rest)
        }
        if raw.hasPrefix("+") { return raw }
        return national(raw)
    }

    private static func national(_ d: String) -> String {
        let chars = Array(d)
        // 手机号：1 开头、第二位 3–9。
        if chars.count >= 2, chars[0] == "1", ("3"..."9").contains(chars[1]), chars.count <= 11 {
            return group(chars, sizes: [3, 4, 4])
        }
        // 带长途冠字的固话：010 / 02x 是三位区号，其余四位。
        if chars.count >= 2, chars[0] == "0", chars[1] != "0" {
            let area = (chars[1] == "1" || chars[1] == "2") ? 3 : 4
            guard chars.count > area, chars.count <= area + 8 else { return d }
            return group(chars, sizes: [area, 4, 4])
        }
        return d
    }

    private static func group(_ chars: [Character], sizes: [Int]) -> String {
        var parts: [String] = []
        var index = 0
        for size in sizes where index < chars.count {
            let end = min(index + size, chars.count)
            parts.append(String(chars[index..<end]))
            index = end
        }
        if index < chars.count { parts.append(String(chars[index...])) }
        return parts.joined(separator: " ")
    }
}

/// 拨号盘上的一个圆键。按下即输入（和系统电话一样），按住可触发长按动作（0 → +，退格 → 清空）。
///
/// 不用 `Button`：系统按钮在松手时才触发，也没法区分长按后松手，0 键长按输入 + 做不出来。
struct DialPadKey<Label: View>: View {
    let diameter: CGFloat
    var filled = true
    let accessibilityLabel: String
    var longPressLabel: String?
    let onPress: () -> Void
    var onLongPress: (() -> Void)?
    @ViewBuilder let label: () -> Label

    // 按下高亮和长按计时是瞬时的交互状态，放视图里没问题。
    @State private var isPressed = false
    @State private var pressCount = 0
    @State private var longPressTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            if filled {
                Circle().fill(isPressed ? AnyShapeStyle(.fill) : AnyShapeStyle(.fill.tertiary))
            } else {
                Circle().fill(isPressed ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.clear))
            }
            label()
        }
        .frame(width: diameter, height: diameter)
        .contentShape(.circle)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !isPressed else { return }
                    isPressed = true
                    pressCount += 1
                    onPress()
                    scheduleLongPress()
                }
                .onEnded { _ in
                    isPressed = false
                    longPressTask?.cancel()
                    longPressTask = nil
                }
        )
        .sensoryFeedback(.impact(weight: .light), trigger: pressCount)
        .accessibilityElement()
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onPress() }
        .accessibilityActions {
            if let onLongPress, let longPressLabel {
                Button(longPressLabel) { onLongPress() }
            }
        }
    }

    private func scheduleLongPress() {
        guard let onLongPress else { return }
        longPressTask?.cancel()
        longPressTask = Task {
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled, isPressed else { return }
            pressCount += 1
            onLongPress()
        }
    }
}

/// 3×4 数字键。电话 tab 的拨号盘和通话中的按键音键盘共用。
struct DialPadGrid: View {
    let diameter: CGFloat
    /// 按下一个键（"0"…"9"、"*"、"#"）。
    let onKey: (String) -> Void
    /// 长按 0。nil 表示不支持（通话中的按键音没有 +）。
    var onLongPressZero: (() -> Void)?

    private static let keys: [(String, String?)] = [
        ("1", nil), ("2", "ABC"), ("3", "DEF"),
        ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
        ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"),
        ("*", nil), ("0", "+"), ("#", nil),
    ]

    var body: some View {
        Grid(horizontalSpacing: diameter * 0.3, verticalSpacing: diameter * 0.2) {
            ForEach(0..<4, id: \.self) { row in
                GridRow {
                    ForEach(0..<3, id: \.self) { column in
                        let (digit, letters) = Self.keys[row * 3 + column]
                        // 按键音没有 +，0 键下面就不标。
                        key(digit, digit == "0" && onLongPressZero == nil ? nil : letters)
                    }
                }
            }
        }
    }

    private func key(_ digit: String, _ letters: String?) -> some View {
        let isZero = digit == "0"
        return DialPadKey(
            diameter: diameter,
            accessibilityLabel: Self.spoken(digit),
            longPressLabel: isZero && onLongPressZero != nil ? localized("输入加号") : nil,
            onPress: { onKey(digit) },
            onLongPress: isZero ? onLongPressZero : nil
        ) {
            VStack(spacing: -diameter * 0.03) {
                Text(digit)
                    .font(.system(size: diameter * (digit == "*" ? 0.5 : 0.42), weight: .regular))
                    .baselineOffset(digit == "*" ? -diameter * 0.08 : 0)
                Text(letters ?? " ")
                    .font(.system(size: diameter * 0.13, weight: .semibold))
                    .tracking(diameter * 0.02)
                    .opacity(letters == nil ? 0 : 1)
            }
            .foregroundStyle(.primary)
        }
    }

    static func spoken(_ digit: String) -> String {
        switch digit {
        case "*": localized("星号")
        case "#": localized("井号")
        default: digit
        }
    }
}

/// 绿色拨打按钮。真的 `Button`：松手才拨出，避免误触。
struct DialCallButton: View {
    let diameter: CGFloat
    var label: LocalizedStringKey = "呼叫"
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: "phone.fill")
                .font(.system(size: diameter * 0.4))
                .foregroundStyle(.white)
                .frame(width: diameter, height: diameter)
                .background(.green, in: .circle)
        }
        .buttonStyle(RoundKeyButtonStyle())
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityLabel(label)
    }
}

/// 圆形按钮按下时稍微变暗。
struct RoundKeyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? -0.12 : 0)
            .contentShape(.circle)
    }
}

/// 电话 tab 的拨号盘：compact 下在 sheet 里，regular 下在右栏。
/// 输入的号码在 `AppNavigation.keypadNumber`，折叠/展开、关掉再打开都不丢。
struct KeypadView: View {
    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory

    var body: some View {
        GeometryReader { proxy in
            let d = Self.diameter(for: proxy.size)
            // 横屏 sheet、大字号放不下时：号码和键盘滚动，拨打那一行钉在底部，始终能按到。
            ViewThatFits(in: .vertical) {
                VStack(spacing: 0) {
                    Spacer(minLength: 8)
                    paddedNumberDisplay
                    // 号码和键盘作为一个整体居中，宽屏右栏里不会一上一下拉开。
                    Spacer(minLength: 12)
                        .frame(maxHeight: d * 0.8)
                    keypad(diameter: d)
                        .padding(.bottom, d * 0.2)
                    callRow(diameter: d)
                    Spacer(minLength: 12)
                }
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(spacing: d * 0.2) {
                            paddedNumberDisplay
                            keypad(diameter: d)
                        }
                        .padding(.vertical, 8)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    callRow(diameter: d)
                        .padding(.vertical, 8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// 按可用空间决定键的直径：系统电话约 78pt，小屏（Duo 外屏）缩小，宽屏不再放大。
    /// 下限 44 是最小可点尺寸，再放不下就改成滚动布局。
    static func diameter(for size: CGSize) -> CGFloat {
        let byWidth = (size.width - 48) / 3.6
        // 4 行数字 + 行距 + 1 行拨打约 5.8 个直径；号码显示和上下留白约 111pt。
        let byHeight = (size.height - 111) / 5.8
        return max(44, min(80, byWidth, byHeight))
    }

    private var paddedNumberDisplay: some View {
        numberDisplay
            .padding(.horizontal, 24)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func keypad(diameter d: CGFloat) -> some View {
        DialPadGrid(diameter: d, onKey: append, onLongPressZero: replaceTrailingZeroWithPlus)
    }

    private func callRow(diameter d: CGFloat) -> some View {
        HStack(spacing: d * 0.3) {
            Color.clear.frame(width: d, height: d)
            DialCallButton(diameter: d) { dial() }
                .disabled(navigation.keypadNumber.isEmpty)
            deleteKey(diameter: d)
        }
    }

    private var numberDisplay: some View {
        let number = navigation.keypadNumber
        // 两行的高度都不能随内容变：号码太长缩小字号时 Text 会变矮，"粘贴"按钮又比姓名那行高，
        // 高度一变，下面整个键盘就跟着跳。所以每行都叠一个看不见的占位，高度取两者中较大的。
        return VStack(spacing: 6) {
            ZStack {
                Text(" ")
                    .font(.system(size: 36, weight: .regular))
                    .hidden()
                    .accessibilityHidden(true)
                Text(number.isEmpty ? " " : DialFormat.display(number))
                    .font(.system(size: 36, weight: .regular))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .truncationMode(.head)
                    .accessibilityLabel(number.isEmpty ? "未输入号码" : "号码")
                    .accessibilityValue(number.isEmpty ? "" : CodeChip.spelledOut(number))
                    .contextMenu {
                        if !number.isEmpty {
                            Button("复制", systemImage: "doc.on.doc") { Clipboard.copy(number) }
                        }
                    }
            }
            ZStack {
                // 粘贴按钮一直占着位置，有号码时只是看不见、点不到。
                PasteButton(payloadType: String.self, onPaste: KeypadPaste.handler { navigation.keypadNumber = $0 })
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .opacity(number.isEmpty ? 1 : 0)
                    .allowsHitTesting(number.isEmpty)
                    .accessibilityHidden(!number.isEmpty)
                if !number.isEmpty, let name = matchedName {
                    Text(name)
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(minHeight: 30)
        }
    }

    private var matchedName: String? {
        let number = navigation.keypadNumber
        guard number.count >= 3 else { return nil }
        return directory.contactName(for: PeerInput.normalize(number))
    }

    private func deleteKey(diameter d: CGFloat) -> some View {
        DialPadKey(
            diameter: d,
            filled: false,
            accessibilityLabel: localized("删除"),
            longPressLabel: localized("全部清除"),
            onPress: { if !navigation.keypadNumber.isEmpty { navigation.keypadNumber.removeLast() } },
            onLongPress: { navigation.keypadNumber = "" }
        ) {
            Image(systemName: "delete.left")
                .font(.system(size: d * 0.32))
                .foregroundStyle(.secondary)
        }
        .opacity(navigation.keypadNumber.isEmpty ? 0 : 1)
        .allowsHitTesting(!navigation.keypadNumber.isEmpty)
        .accessibilityHidden(navigation.keypadNumber.isEmpty)
    }

    private func append(_ key: String) {
        guard navigation.keypadNumber.count < DialFormat.maxLength else { return }
        navigation.keypadNumber.append(key)
    }

    /// 和系统电话一样：按住 0 时先输入了 0，长按到时把它换成 +（只允许在开头）。
    private func replaceTrailingZeroWithPlus() {
        var number = navigation.keypadNumber
        if number.hasSuffix("0") { number.removeLast() }
        guard number.isEmpty else { return }
        navigation.keypadNumber = "+"
    }

    private func dial() {
        let number = navigation.keypadNumber
        guard !number.isEmpty else { return }
        navigation.placeCall(to: number, in: session, fromKeypad: true)
    }
}

/// `PasteButton` 的回调不保证在主线程，单独在非隔离上下文里造闭包，再切回主线程。
nonisolated enum KeypadPaste {
    static func handler(_ apply: @escaping @MainActor (String) -> Void) -> ([String]) -> Void {
        { strings in
            let text = DialFormat.sanitize(strings.first ?? "")
            guard !text.isEmpty else { return }
            Task { @MainActor in apply(text) }
        }
    }
}
