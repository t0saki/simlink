import SimlinkCore
import SwiftUI

extension VerificationCode.Kind {
    /// "验证码" / "取件码"
    var label: String {
        switch self {
        case .verification: "验证码"
        case .pickup: "取件码"
        }
    }
}

/// 一键复制验证码 / 取件码的按钮：显示码本身，点一下复制、轻触反馈、短暂显示"已复制"。
///
/// 验证码按敏感内容复制（不同步到其他设备、10 分钟后自动清掉）；取件码按普通文字复制。
/// 放在列表行里也能单独点（不会触发行的选中）。
struct CodeChip: View {
    enum Style {
        /// 列表行、横幅里用的小号。
        case compact
        /// 对话气泡下方、详情页用的常规号。
        case regular
    }

    let code: String
    let kind: VerificationCode.Kind
    var style: Style = .regular
    /// 码前面带上"复制验证码"字样（对话气泡下方用），见 `labeled()`。
    private var showsKindLabel = false

    /// 复制状态是纯展示用的瞬时状态，放视图里没问题。
    @State private var copyCount = 0
    @State private var showsCopied = false

    /// 选中的列表行（蓝底）里，默认的蓝色会看不见。
    @Environment(\.backgroundProminence) private var backgroundProminence

    private var tint: Color {
        if backgroundProminence == .increased { return .white }
        return showsCopied ? .green : .accentColor
    }

    init(code: String, kind: VerificationCode.Kind, style: Style = .regular) {
        self.code = code
        self.kind = kind
        self.style = style
    }

    init(_ detected: VerificationCode, style: Style = .regular) {
        self.init(code: detected.code, kind: detected.kind, style: style)
    }

    var body: some View {
        Button(action: copy) {
            HStack(spacing: 5) {
                Image(systemName: showsCopied ? "checkmark" : "doc.on.doc")
                    .imageScale(.small)
                    .contentTransition(.symbolEffect(.replace))
                if showsKindLabel, !showsCopied {
                    Text("复制\(kind.label)")
                }
                Text(showsCopied ? "已复制" : code)
                    .monospacedDigit()
                    .fontWeight(.semibold)
                    .contentTransition(.opacity)
            }
            .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(style == .compact ? .small : .regular)
        .tint(tint)
        .sensoryFeedback(.success, trigger: copyCount)
        .animation(.snappy, value: showsCopied)
        .accessibilityLabel(showsCopied ? "已复制\(kind.label)" : "复制\(kind.label)")
        .accessibilityValue(Self.spelledOut(code))
        .accessibilityHint("复制到剪贴板")
    }

    /// 显示成"复制验证码 482913"，用在不看上下文也要一眼明白的地方。
    func labeled() -> CodeChip {
        var chip = self
        chip.showsKindLabel = true
        return chip
    }

    private func copy() {
        switch kind {
        case .verification: Clipboard.copySensitive(code)
        case .pickup: Clipboard.copy(code)
        }
        copyCount += 1
        showsCopied = true
        let current = copyCount
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            if copyCount == current { showsCopied = false }
        }
    }

    /// VoiceOver 逐位读数字，而不是读成"四十八万……"。
    static func spelledOut(_ code: String) -> String {
        code.map(String.init).joined(separator: " ")
    }
}

#Preview("验证码") {
    VStack(spacing: 20) {
        CodeChip(code: "482913", kind: .verification)
        CodeChip(code: "3-2-1047", kind: .pickup)
        CodeChip(code: "482913", kind: .verification, style: .compact)
        List {
            HStack {
                Text("【工商银行】验证码 482913").lineLimit(1)
                Spacer()
                CodeChip(code: "482913", kind: .verification, style: .compact)
            }
        }
    }
    .padding()
}
