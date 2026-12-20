import SimlinkCore
import SimlinkStore
import SwiftUI

/// 对话里的一条消息，连同预先算好的显示内容（识别验证码、链接在后台做，滚动时不重算）。
nonisolated struct MessageItem: Identifiable, Equatable, Sendable {
    let message: Message
    let code: VerificationCode?
    let text: AttributedString

    var id: String { message.id }

    init(_ message: Message) {
        self.message = message
        let code = message.isIncoming ? VerificationCode.detect(in: message.body) : nil
        self.code = code
        self.text = MessageText.attributed(message.body, code: code, isOutgoing: !message.isIncoming)
    }

    static func build(_ messages: [Message]) -> [MessageItem] {
        messages.map(MessageItem.init)
    }
}

/// 一个气泡，加上它下面的验证码按钮或发送状态。
struct MessageBubbleRow: View {
    let item: MessageItem
    /// 是不是最后一条自己发的（"已发送"只在这条下面显示）。
    let isLastOutgoing: Bool
    let senderName: String
    /// 从搜索结果进来时短暂高亮。
    var isHighlighted = false
    /// 失败消息的"重试 / 删除"选项是否弹出。状态放在 `MessagesUIState`，这里只绑定。
    @Binding var showsFailedActions: Bool
    /// 删除这条前的确认是否弹出。删了网关和其他设备上也没了，不能一点就删。
    @Binding var confirmsDeletion: Bool
    var onRetry: () -> Void
    var onSelectText: () -> Void
    var onDelete: () -> Void

    private func onTapFailed() { showsFailedActions = true }
    private func requestDelete() { confirmsDeletion = true }

    private var message: Message { item.message }
    private var isOutgoing: Bool { !message.isIncoming }
    private var isFailed: Bool { isOutgoing && message.status == .failed }
    private var isPending: Bool { isOutgoing && (message.status == .queued || message.status == .sending) }

    var body: some View {
        VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 6) {
                if isOutgoing { Spacer(minLength: 48) }
                bubble
                if isFailed {
                    Button(action: onTapFailed) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("未能发送，重试或删除")
                }
                if !isOutgoing { Spacer(minLength: 48) }
            }
            // 挂在气泡这一行上，iPad / 两栏时弹出框指向这条消息。
            .confirmationDialog("未能发送", isPresented: $showsFailedActions, titleVisibility: .visible) {
                Button("重新发送", action: onRetry)
                Button("删除", role: .destructive, action: onDelete)
                Button("取消", role: .cancel) {}
            } message: {
                Text(message.error ?? localized("发送失败"))
            }

            if let code = item.code {
                CodeChip(code).labeled()
                    .padding(.leading, 4)
            }
            footer
        }
        .frame(maxWidth: .infinity, alignment: isOutgoing ? .trailing : .leading)
    }

    private var bubble: some View {
        Text(item.text)
            .font(.body)
            .foregroundStyle(isOutgoing ? Color.white : Color.primary)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(
                isOutgoing ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color(.secondarySystemFill)),
                in: .rect(cornerRadius: 18))
            .background {
                if isHighlighted {
                    RoundedRectangle(cornerRadius: 22)
                        .fill(Color.yellow.opacity(0.35))
                        .padding(-5)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: 560, alignment: isOutgoing ? .trailing : .leading)
            .fixedSize(horizontal: false, vertical: true)
            .opacity(isPending ? 0.7 : 1)
            .contentShape(.contextMenuPreview, .rect(cornerRadius: 18))
            .contextMenu { menu }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(isOutgoing ? localized("我") : senderName)：\(message.body)")
            .accessibilityValue(accessibilityStatus)
            .accessibilityAction(named: "复制") { Clipboard.copy(message.body) }
            .accessibilityAction(named: "删除", requestDelete)
            // 挂在气泡上：iPad / 两栏时弹出框指向这条消息。
            .confirmationDialog("删除这条信息？", isPresented: $confirmsDeletion, titleVisibility: .visible) {
                Button("删除", role: .destructive, action: onDelete)
                Button("取消", role: .cancel) {}
            } message: {
                Text("会从这台设备和网关上删除，无法恢复。")
            }
    }

    @ViewBuilder
    private var menu: some View {
        Button("复制", systemImage: "doc.on.doc") { Clipboard.copy(message.body) }
        if let code = item.code {
            Button("复制\(code.kind.label)", systemImage: "number") {
                ThreadRow.copy(code)
            }
        }
        Button("选择文本", systemImage: "selection.pin.in.out", action: onSelectText)
        if isFailed {
            Button("重新发送", systemImage: "arrow.clockwise", action: onRetry)
        }
        Divider()
        Button("删除…", systemImage: "trash", role: .destructive, action: requestDelete)
    }

    @ViewBuilder
    private var footer: some View {
        if isFailed {
            Button(action: onTapFailed) {
                Text("未能发送：\(message.error ?? localized("发送失败"))。轻点重试")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.trailing)
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            .accessibilityHidden(true)
        } else if isPending {
            Text(message.status == .sending ? "正在发送…" : "等待发送…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
                .accessibilityHidden(true)
        } else if isOutgoing, isLastOutgoing {
            Text(message.status == .delivered ? "已送达" : "已发送")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
                .accessibilityHidden(true)
        }
    }

    private var accessibilityStatus: String {
        let time = AppFormat.fullTimestamp(message.date)
        guard isOutgoing else { return time }
        switch message.status {
        case .queued: return localized("等待发送，\(time)")
        case .sending: return localized("正在发送，\(time)")
        case .failed: return localized("未能发送，\(message.error ?? "")，\(time)")
        case .delivered: return localized("已送达，\(time)")
        case .sent: return localized("已发送，\(time)")
        case .received: return time
        }
    }
}

/// 对话里的时间分组标题。
struct ConversationTimeHeader: View {
    let date: Date

    var body: some View {
        Text(AppFormat.sectionHeader(date))
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

#Preview("气泡") {
    let now = Date.now.millisecondsSince1970
    let samples = [
        Message(id: "1", peer: "95588", direction: .incoming,
                body: "【工商银行】验证码 482913，您正在登录手机银行，5分钟内有效。详询 95588 或 https://example.com",
                timestamp: now, status: .received),
        Message(id: "2", peer: "95588", direction: .outgoing, body: "好的，谢谢", timestamp: now, status: .sending),
        Message(id: "3", peer: "95588", direction: .outgoing, body: "到时候提前跟你说 #fail", timestamp: now,
                status: .failed, error: "号码无法接通"),
        Message(id: "4", peer: "95588", direction: .outgoing, body: "收到", timestamp: now, status: .sent),
    ]
    ScrollView {
        VStack(spacing: 8) {
            ConversationTimeHeader(date: .now)
            ForEach(MessageItem.build(samples)) { item in
                MessageBubbleRow(item: item, isLastOutgoing: item.id == "4", senderName: "95588",
                                 showsFailedActions: .constant(false), confirmsDeletion: .constant(false),
                                 onRetry: {}, onSelectText: {}, onDelete: {})
            }
        }
        .padding()
    }
}
