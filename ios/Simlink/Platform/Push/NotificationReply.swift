import Foundation
import SimlinkCore
import SimlinkStore
import UserNotifications
import os

/// 通知上"回复"的结果。
enum ReplyResult: Hashable, Sendable {
    /// 网关收下了。
    case sent
    /// 没发出去，`reason` 是给人看的原因。
    case failed(reason: String)
}

/// 能把一条回复发出去的会话。真实实现是 `Session`，单元测试换成假的。
protocol ReplySending: AnyObject {
    /// 发出去，成功后把会话标为已读。app 在后台时先让会话能写库、联网，做完收尾（`Session.performInBackground`）。
    /// 超过 `timeLimit` 返回 nil。
    func sendReply(_ text: String, to peer: PeerID, timeLimit: Duration) async -> ReplyResult?
}

/// 投递一条本地通知。真实实现是 `UNUserNotificationCenter`，单元测试换成假的。
protocol LocalNotificationPosting {
    func post(_ notification: LocalNotification) async
}

/// app 自己发的通知（目前只有"回复没发出去"）。
nonisolated struct LocalNotification: Hashable, Sendable {
    var title: String
    var body: String
    var threadIdentifier: String
    var userInfo: [String: String]

    /// 标记"回复没发出去"的 userInfo 字段。前台时这条也要弹出来：app 里没有别的提示。
    static let replyFailedKey = "reply_failed"

    static func isReplyFailure(_ userInfo: [AnyHashable: Any]) -> Bool {
        userInfo[replyFailedKey] != nil
    }
}

/// 通知上的"回复"：经当前会话发出去，没发出去时发一条本地通知，点开进那个会话（失败的那条在会话里能重试）。
final class NotificationReplier {
    /// 收到回复时的会话状态。
    enum Target {
        case session(any ReplySending)
        /// 没配对，或者正在解除配对。
        case notPaired
        /// 暂时读不到凭据（重启后还没解锁过）。
        case unavailable
    }

    /// 系统给通知操作约 30 秒，留出收尾和投递失败通知的余量。
    static let defaultTimeLimit: Duration = .seconds(25)

    private let target: () -> Target
    private let poster: any LocalNotificationPosting
    private let timeLimit: Duration

    private static let log = Logger(subsystem: AppLog.subsystem, category: "notifications")

    init(target: @escaping () -> Target, poster: any LocalNotificationPosting, timeLimit: Duration = defaultTimeLimit) {
        self.target = target
        self.poster = poster
        self.timeLimit = timeLimit
    }

    /// 发出回复，等到有结果（或超时）才返回：调用方返回时系统就会收回后台时间。
    @discardableResult
    func reply(_ request: ReplyRequest) async -> ReplyResult {
        let result: ReplyResult
        switch target() {
        case .session(let sender):
            result = await sender.sendReply(request.text, to: request.peer, timeLimit: timeLimit)
                ?? .failed(reason: ReplyText.timedOut())
        case .notPaired:
            result = .failed(reason: ReplyText.notPaired())
        case .unavailable:
            result = .failed(reason: ReplyText.unavailable())
        }
        switch result {
        case .sent:
            Self.log.info("通知上的回复已发出")
        case .failed:
            Self.log.error("通知上的回复没发出去")
            await poster.post(Self.failureNotification(for: request, result: result))
        }
        return result
    }

    /// 没发出去时的本地通知：标题沿用原通知（对端的显示名），点开进那个会话。
    static func failureNotification(
        for request: ReplyRequest, result: ReplyResult, in language: AppLanguage = .current
    ) -> LocalNotification {
        let reason = if case .failed(let reason) = result { reason } else { "" }
        let title = request.title.isEmpty ? Peer(request.peer).displayNumber(in: language) : request.title
        return LocalNotification(
            title: title,
            body: ReplyText.notSent(reason: reason, in: language),
            threadIdentifier: request.threadIdentifier,
            // type + peer 和解密后的新短信通知一样，点开走 `NotificationDestination` 进会话。
            userInfo: ["type": "sms", "peer": request.peer, LocalNotification.replyFailedKey: "1"])
    }
}

/// 回复相关的文案。
nonisolated enum ReplyText {
    static func notSent(reason: String, in language: AppLanguage = .current) -> String {
        localized("回复没有发出去：\(reason)", in: language)
    }

    /// 超时时发件可能还在路上（库里那条下次打开 app 时会接着提交），所以只说没等到，不说一定失败。
    static func timedOut(in language: AppLanguage = .current) -> String {
        localized("网关迟迟没有回应，请打开会话查看是否已发出", in: language)
    }

    static func notPaired(in language: AppLanguage = .current) -> String {
        localized("Simlink 还没有和网关配对", in: language)
    }

    static func unavailable(in language: AppLanguage = .current) -> String {
        localized("暂时读不到配对信息，请解锁 iPhone 后再试", in: language)
    }

    static func tooLongSavedAsDraft(in language: AppLanguage = .current) -> String {
        localized("信息太长，已存为草稿", in: language)
    }
}

/// 真实的本地通知投递。
struct SystemNotificationPoster: LocalNotificationPosting {
    private static let log = Logger(subsystem: AppLog.subsystem, category: "notifications")

    func post(_ notification: LocalNotification) async {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.threadIdentifier = notification.threadIdentifier
        content.userInfo = notification.userInfo
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            Self.log.error("投递本地通知失败：\(String(describing: type(of: error)), privacy: .public)")
        }
    }
}

extension Session: ReplySending {
    func sendReply(_ text: String, to peer: PeerID, timeLimit: Duration) async -> ReplyResult? {
        await performInBackground(timeLimit: timeLimit) { session in
            await session.deliverReply(text, to: peer)
        }
    }

    private func deliverReply(_ text: String, to peer: PeerID) async -> ReplyResult {
        let message: Message
        do {
            message = try await messages.send(to: peer, body: text)
        } catch {
            // 校验没过（太长）或者库出错：什么都没写进库，把文字放回草稿，打开会话还能改了再发。
            await drafts.keep(text, for: peer)
            if case MessageService.ComposeError.tooLong = error {
                return .failed(reason: ReplyText.tooLongSavedAsDraft())
            }
            return .failed(reason: MessageService.failureReason(for: error))
        }
        // 网关没收下：库里已经是一条失败的消息，带着原因，会话里点它就能重发。
        if message.status == .failed {
            return .failed(reason: message.error ?? MessageService.failureReason(for: CancellationError()))
        }
        // 提交被取消（正在解除配对）：还是本地那条 queued。
        if message.isUnconfirmed {
            return .failed(reason: MessageService.failureReason(for: CancellationError()))
        }
        // 回了就算看过了，和系统"信息"一致。标已读失败不影响"已发出"。
        try? await messages.markThreadRead(peer: peer)
        return .sent
    }
}
