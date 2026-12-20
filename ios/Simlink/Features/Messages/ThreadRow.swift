import SimlinkCore
import SwiftUI

/// 会话列表里的一行。真实会话和"只有草稿 / 刚开始写"的新会话共用。
struct ThreadRow: View {
    let peer: PeerID
    /// 新会话还没有消息时为 nil。
    let lastMessage: Message?
    let unreadCount: Int
    let draft: String?

    @Environment(PeerDirectory.self) private var directory
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// 文字栏的宽度，决定验证码放在预览右侧还是下方。纯布局用的瞬时状态。
    @State private var contentWidth: CGFloat = 320

    init(peer: PeerID, lastMessage: Message?, unreadCount: Int = 0, draft: String? = nil) {
        self.peer = peer
        self.lastMessage = lastMessage
        self.unreadCount = unreadCount
        self.draft = draft
    }

    init(_ thread: ThreadSummary) {
        self.init(peer: thread.peer, lastMessage: thread.lastMessage, unreadCount: thread.unreadCount, draft: thread.draft)
    }

    private var hasDraft: Bool {
        guard let draft else { return false }
        return !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isFailed: Bool {
        lastMessage.map { $0.direction == .outgoing && $0.status == .failed } ?? false
    }

    var body: some View {
        let code = lastMessage.flatMap { ThreadRow.visibleCode(in: $0) }
        // 未读点 + 头像占掉的宽度。
        let leading: CGFloat = dynamicTypeSize.isAccessibilitySize ? 20 : 70
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(unreadCount > 0 ? AnyShapeStyle(.foreground) : AnyShapeStyle(.clear))
                .rowForeground(.tint)
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)
            // 辅助功能字号下不显示头像（与通话记录一致），把宽度留给号码，免得长号码被拆成两行。
            if !dynamicTypeSize.isAccessibilitySize {
                PeerAvatar(peer: peer, size: 44)
                    .padding(.trailing, 4)
            }
            VStack(alignment: .leading, spacing: 2) {
                // 大字号下名字和时间并排放不下，时间另起一行，名字不截断。
                let titleLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
                titleLayout {
                    Text(directory.displayName(for: peer))
                        .font(.headline)
                        .rowForeground(.primary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 4) }
                    if let lastMessage {
                        Text(AppFormat.listTimestamp(lastMessage.date))
                            .font(.subheadline)
                            .rowForeground(.secondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                }
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }

                if let code, dynamicTypeSize.isAccessibilitySize || contentWidth < 280 {
                    // 大字号或窄栏（iPad 竖屏侧栏）横向放不下，码另起一行。
                    preview
                    CodeChip(code, style: .compact)
                } else {
                    HStack(alignment: .center, spacing: 8) {
                        preview
                        Spacer(minLength: 0)
                        if let code {
                            CodeChip(code, style: .compact)
                                .fixedSize()
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .onGeometryChange(for: CGFloat.self) { [leading] in $0.size.width - leading } action: { contentWidth = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(code: code))
        .accessibilityActions {
            if let code {
                Button("复制\(code.kind.label)") { ThreadRow.copy(code) }
            }
        }
    }

    @ViewBuilder
    private var preview: some View {
        Group {
            if hasDraft, let draft {
                RowPrefixedText(prefix: Text("草稿："), text: draft.replacingOccurrences(of: "\n", with: " "))
            } else if let lastMessage {
                if isFailed {
                    RowPrefixedText(
                        prefix: Text("\(Image(systemName: "exclamationmark.circle.fill")) 未能发送："), text: lastMessage.body)
                } else {
                    Text(lastMessage.body).rowForeground(.secondary)
                }
            } else {
                Text("新信息").rowForeground(.secondary)
            }
        }
        .font(.subheadline)
        .lineLimit(2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func accessibilityText(code: VerificationCode?) -> String {
        var parts = [directory.displayName(for: peer)]
        if unreadCount > 0 { parts.append(localized("\(unreadCount) 条未读")) }
        if hasDraft, let draft {
            parts.append(localized("草稿：\(draft)"))
        } else if let lastMessage {
            if isFailed { parts.append(localized("未能发送")) }
            parts.append(lastMessage.body)
        } else {
            parts.append(localized("新信息"))
        }
        if let code { parts.append("\(code.kind.label) \(CodeChip.spelledOut(code.code))") }
        if let lastMessage { parts.append(AppFormat.listTimestamp(lastMessage.date)) }
        return spokenList(parts)
    }

    // MARK: - 验证码

    /// 列表里直接露出验证码的时效：没读过的一直露；读过的只在码大概率还有效的这段时间内露。
    nonisolated static let recentCodeWindow: TimeInterval = 10 * 60

    /// 这条消息在列表里要不要露出验证码、露哪个。
    nonisolated static func visibleCode(in message: Message, now: Date = .now) -> VerificationCode? {
        guard message.isIncoming else { return nil }
        guard !message.isRead || now.timeIntervalSince(message.date) < recentCodeWindow else { return nil }
        return VerificationCode.detect(in: message.body)
    }

    static func copy(_ code: VerificationCode) {
        switch code.kind {
        case .verification: Clipboard.copySensitive(code.code)
        case .pickup: Clipboard.copy(code.code)
        }
        Haptics.success()
    }
}

#Preview("会话行") {
    let now = Date.now.millisecondsSince1970
    List {
        ThreadRow(peer: "95588", lastMessage: Message(
            id: "1", peer: "95588", direction: .incoming,
            body: "【工商银行】验证码 482913，您正在登录手机银行，5分钟内有效。", timestamp: now - 60_000,
            status: .received, isRead: false), unreadCount: 1)
        ThreadRow(peer: "+8613912345678", lastMessage: Message(
            id: "2", peer: "+8613912345678", direction: .outgoing, body: "到时候提前跟你说",
            timestamp: now - 3_600_000, status: .failed, error: "号码无法接通"))
        ThreadRow(peer: "+8613800138000", lastMessage: Message(
            id: "3", peer: "+8613800138000", direction: .incoming, body: "好👌",
            timestamp: now - 86_400_000, status: .received), draft: "周末打电话")
        ThreadRow(peer: "+8615600001234", lastMessage: nil)
    }
    .listStyle(.plain)
    .environment(PeerDirectory(previewContacts: ["13912345678": "张伟"]))
}
