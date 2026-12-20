import SwiftUI

/// 列表行里文字、图标的颜色角色。选中行（强调色底）里统一换成白色系，信息、电话两个列表一个规则。
enum RowTone {
    case primary
    case secondary
    /// 未接来电、"草稿："、"未能发送："这类红字。
    case alert
    /// 行尾的电话按钮、未读点这类强调色。
    case tint

    /// - Parameter selected: 行处于强调色底的选中态（`backgroundProminence == .increased`）。
    func style(selected: Bool) -> AnyShapeStyle {
        if selected {
            return self == .secondary ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.white)
        }
        switch self {
        case .primary: return AnyShapeStyle(.primary)
        case .secondary: return AnyShapeStyle(.secondary)
        case .alert: return AnyShapeStyle(.red)
        case .tint: return AnyShapeStyle(.tint)
        }
    }
}

extension View {
    /// 按角色设置前景色，选中行里自动换成看得清的白色。
    ///
    /// 选中态要在修饰器（或子视图）里读：在行自己的 body 里读 `backgroundProminence` 拿不到列表给的值，
    /// 头像（`PeerAvatar`）、验证码胶囊（`CodeChip`）都是在自己的 body 里读的。
    func rowForeground(_ tone: RowTone) -> some View {
        modifier(RowForegroundModifier(tone: tone))
    }
}

private struct RowForegroundModifier: ViewModifier {
    let tone: RowTone
    @Environment(\.backgroundProminence) private var backgroundProminence

    func body(content: Content) -> some View {
        content.foregroundStyle(tone.style(selected: backgroundProminence == .increased))
    }
}

/// 一段"红色前缀 + 普通正文"的文字（"草稿：…"、"未能发送：…"）。前缀在选中行里也换成白色。
struct RowPrefixedText: View {
    let prefix: Text
    let text: String

    @Environment(\.backgroundProminence) private var backgroundProminence

    var body: some View {
        let selected = backgroundProminence == .increased
        Text("\(prefix.foregroundStyle(RowTone.alert.style(selected: selected)))\(text)")
            .foregroundStyle(RowTone.secondary.style(selected: selected))
    }
}
