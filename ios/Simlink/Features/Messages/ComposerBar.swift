import SimlinkCore
import SimlinkStore
import SwiftUI

/// 对话页底部的输入栏。文字直接绑草稿（`session.drafts`），不存在视图里。
struct ComposerBar: View {
    let peer: PeerID
    /// 点了发送（输入框已清空、消息还在入库）时调用，对话页据此滚到底。
    var onSend: () -> Void

    @Environment(Session.self) private var session
    @Environment(AppModel.self) private var app
    @State private var sendCount = 0
    @ScaledMetric(relativeTo: .body) private var sendButtonSize: CGFloat = 30

    var body: some View {
        let text = session.drafts.text(for: peer)
        let check = ComposeCheck(text: text, limit: limit)
        VStack(alignment: .leading, spacing: 6) {
            if let note = Self.recipientNote(for: Peer(peer)) {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            if let hint = hint(for: check) {
                Text(hint.text)
                    .font(.footnote)
                    .foregroundStyle(hint.color)
                    .padding(.horizontal, 16)
                    .transition(.opacity)
            }
            HStack(alignment: .bottom, spacing: 6) {
                TextField("短信", text: session.drafts.binding(for: peer), axis: .vertical)
                    .lineLimit(1...6)
                    .accessibilityIdentifier("composer")
                    .padding(.vertical, 8)
                    .padding(.leading, 16)
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: sendButtonSize))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, check.canSend ? Color.accentColor : Color.secondary.opacity(0.4))
                }
                .buttonStyle(.plain)
                .disabled(!check.canSend)
                .padding(.trailing, 4)
                .padding(.bottom, 3)
                .accessibilityLabel("发送")
                .accessibilityHint(check.isTooLong ? "超出长度上限，不能发送" : "")
            }
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .animation(.snappy, value: hint(for: check)?.text)
        .sensoryFeedback(.impact(weight: .light), trigger: sendCount)
        .onChange(of: MessagesUIState.shared.sendButtonRequest) { _, _ in send() }
    }

    /// 按号码规则猜的"可能收不到"：只提醒，不拦，发不发由用户定，结果以网关为准。
    static func recipientNote(for peer: Peer) -> String? {
        guard peer.hasDialableNumber, !peer.isTextable else { return nil }
        return peer.kind == .landline ? localized("这看起来是固定电话，可能收不到短信") : localized("这个号码可能收不到短信")
    }

    private var limit: Int {
        session.gatewayConfig?.limits.smsMaxChars ?? 1000
    }

    private func hint(for check: ComposeCheck) -> (text: String, color: Color)? {
        if check.isTooLong {
            return (localized("超出 \(check.length - limit) 个字，一次最多 \(limit) 个字"), .red)
        }
        if let modem = session.modemStatus, !modem.online, !check.isEmpty {
            return (localized("家里的模块离线，现在发送会失败"), .orange)
        }
        if check.segments.segments > 1 {
            return (localized("将拆成 \(check.segments.segments) 条短信"), .secondary)
        }
        return nil
    }

    private func send() {
        let body = session.drafts.text(for: peer)
        guard ComposeCheck(text: body, limit: limit).canSend else { return }
        let drafts = session.drafts
        let messages = session.messages
        let peer = peer
        // 先清空输入框，消息落库后观察流会把它显示出来；网络在后台提交。
        drafts.clear(peer)
        sendCount += 1
        onSend()
        Task {
            do {
                _ = try await messages.enqueue(to: peer, body: body)
            } catch {
                // 本地校验没过：把字还回去，别让用户白打。
                if drafts.text(for: peer).isEmpty { drafts.setText(body, for: peer) }
                app.notice = AppModel.Notice(title: localized("无法发送"), message: MessagesErrorText.compose(error))
            }
        }
    }
}

/// 没有号码可回的发件人（字母发件人、隐藏号码）：输入栏换成一行说明。
struct NotTextableBar: View {
    let peer: PeerID

    var body: some View {
        Text(reason)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
    }

    private var reason: String {
        switch Peer(peer).kind {
        case .hidden: localized("号码未知，无法回复")
        default: localized("此发件人不支持回复")
        }
    }
}

/// 输入框内容的检查结果：能不能发、会拆成几条。
nonisolated struct ComposeCheck {
    let length: Int
    let limit: Int
    let segments: SMSSegments
    let isEmpty: Bool

    init(text: String, limit: Int) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 与 MessageService 一致：按 Unicode 标量计长度，首尾空白不算。
        length = trimmed.unicodeScalars.count
        self.limit = limit
        isEmpty = trimmed.isEmpty
        segments = SMSSegments.estimate(trimmed)
    }

    var isTooLong: Bool { length > limit }
    var canSend: Bool { !isEmpty && !isTooLong }
}

/// 信息功能的错误文案，按 `AppLanguage` 取。
nonisolated enum MessagesErrorText {
    static func compose(_ error: any Error, in language: AppLanguage = .current) -> String {
        guard let error = error as? MessageService.ComposeError else { return ErrorText.describe(error, in: language) }
        switch error {
        case .emptyBody: return localized("信息内容是空的。", in: language)
        case .tooLong(let length, let limit):
            return localized("信息有 \(length) 个字，超过了网关允许的 \(limit) 个字。", in: language)
        case .recipientNotTextable: return localized("这个发件人没有可回复的号码。", in: language)
        case .messageNotFound: return localized("这条信息已经不在了。", in: language)
        case .notRetryable: return localized("这条信息不需要重新发送。", in: language)
        }
    }
}
