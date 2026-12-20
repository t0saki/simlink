import Foundation
import SimlinkCore
import UserNotifications

/// 用户在系统通知上做了什么、app 要怎么处理。由 response 里的几样值决定，纯函数。
///
/// 通知上的类别和码都是通知服务扩展解密后写的（`PushNotificationContent`）；
/// 解密失败的占位通知没有类别，也就不会有这些按钮，只会走 `open`。
nonisolated enum NotificationResponseAction: Hashable, Sendable {
    /// 点了通知本体：打开会话 / 通话详情，或者只切 tab。
    case open(NotificationDestination)
    /// 回复短信（不打开 app）。
    case reply(ReplyRequest)
    /// 复制验证码 / 取件码（不打开 app）。
    case copyCode(String, kind: VerificationCode.Kind)
    /// 回拨（打开 app）。
    case callBack(PeerID)
    /// 不用做什么：回复内容是空的、缺必要的字段、不认识的操作。
    case none

    init(
        actionIdentifier: String, userText: String?, userInfo: [AnyHashable: Any],
        title: String, threadIdentifier: String
    ) {
        let peer = userInfo["peer"] as? String
        switch actionIdentifier {
        case UNNotificationDefaultActionIdentifier:
            self = .open(NotificationDestination(userInfo: userInfo))
        case NotificationActionID.reply.rawValue:
            let text = userText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let peer, !text.isEmpty else { self = .none; return }
            self = .reply(ReplyRequest(peer: peer, text: text, title: title, threadIdentifier: threadIdentifier))
        case NotificationActionID.copyCode.rawValue:
            guard let code = userInfo[NotificationUserInfoKey.code] as? String, !code.isEmpty else {
                self = .none
                return
            }
            let kind = VerificationCode.Kind(userInfoValue: userInfo[NotificationUserInfoKey.codeKind] as? String)
            self = .copyCode(code, kind: kind)
        case NotificationActionID.callBack.rawValue:
            // 回拨会把 app 打开：拿不到号码时至少像点通知本体一样进通话详情，而不是打开了什么都不做。
            guard let peer, Peer(peer).hasDialableNumber else {
                self = .open(NotificationDestination(userInfo: userInfo))
                return
            }
            self = .callBack(peer)
        default:
            self = .none
        }
    }

    init(response: UNNotificationResponse) {
        let content = response.notification.request.content
        self.init(
            actionIdentifier: response.actionIdentifier,
            userText: (response as? UNTextInputNotificationResponse)?.userText,
            userInfo: content.userInfo,
            title: content.title,
            threadIdentifier: content.threadIdentifier)
    }
}

/// 通知上"回复"要发的一条。
nonisolated struct ReplyRequest: Hashable, Sendable {
    var peer: PeerID
    /// 已去掉首尾空白，非空。
    var text: String
    /// 原通知的标题（对端的显示名）。发不出去时的本地通知沿用它，和原通知看起来是同一个人。
    var title: String
    /// 原通知的分组，失败通知和它排在一起。
    var threadIdentifier: String
}

extension NotificationCategory {
    /// 启动时登记给系统的全部类别。按钮的字取当时的语言（改语言会重启 app）。
    nonisolated static func registrations(in language: AppLanguage = .current) -> Set<UNNotificationCategory> {
        Set(allCases.map { category in
            UNNotificationCategory(
                identifier: category.rawValue,
                actions: category.actions.map { $0.makeAction(in: language) },
                intentIdentifiers: [],
                options: [])
        })
    }
}

extension NotificationActionID {
    /// 回复、复制都不要求解锁（和系统"信息"的回复一致），也不打开 app；回拨要打开 app 走拨号入口。
    nonisolated func makeAction(in language: AppLanguage) -> UNNotificationAction {
        switch self {
        case .reply:
            UNTextInputNotificationAction(
                identifier: rawValue, title: title(in: language), options: [],
                icon: UNNotificationActionIcon(systemImageName: "arrowshape.turn.up.left"),
                textInputButtonTitle: Self.replySendButton(in: language),
                textInputPlaceholder: Self.replyPlaceholder(in: language))
        case .copyCode:
            UNNotificationAction(
                identifier: rawValue, title: title(in: language), options: [],
                icon: UNNotificationActionIcon(systemImageName: "doc.on.doc"))
        case .callBack:
            UNNotificationAction(
                identifier: rawValue, title: title(in: language), options: [.foreground],
                icon: UNNotificationActionIcon(systemImageName: "phone"))
        }
    }
}
