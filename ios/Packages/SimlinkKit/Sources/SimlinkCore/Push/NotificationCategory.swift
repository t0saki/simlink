import Foundation

/// 系统通知的类别（`UNNotificationCategory` 的标识），决定通知上有哪些操作按钮。
///
/// 服务端负载里不带 `category`（docs/api.md 5.2）：解密前不知道对端能不能回，
/// 所以由通知服务扩展解密后按内容设置，app 启动时登记同一组标识。
/// 标识存在已送达的通知里，改名会让通知中心里的旧通知丢掉按钮，保持稳定。
public enum NotificationCategory: String, CaseIterable, Hashable, Sendable {
    /// 短信，对端有可回的号码：回复。
    case reply = "simlink.sms.reply"
    /// 未接来电，有可拨的号码：回拨。
    case callBack = "simlink.call.missed"

    public var actions: [NotificationActionID] {
        switch self {
        case .reply: [.reply]
        case .callBack: [.callBack]
        }
    }

    /// 新短信：能回就带"回复"，字母发件人、隐藏号码不设类别。
    /// 不给"复制验证码"：app 在后台时系统不让写剪贴板，按钮点了没效果。
    public static func sms(peer: Peer) -> NotificationCategory? {
        peer.hasDialableNumber ? .reply : nil
    }

    /// 未接来电：有号码才能回拨，隐藏号码不设类别。
    public static func missedCall(peer: Peer) -> NotificationCategory? {
        peer.hasDialableNumber ? .callBack : nil
    }
}

/// 通知上的操作（`UNNotificationAction` 的标识）。
public enum NotificationActionID: String, CaseIterable, Hashable, Sendable {
    /// 输入文字直接回短信，不打开 app。
    case reply = "simlink.reply"
    /// 打开 app，走统一拨号入口回拨。
    case callBack = "simlink.call-back"

    /// 按钮上的字。登记类别时按当时的语言取一次（改语言会重启 app）。
    public func title(in language: AppLanguage = .current) -> String {
        switch self {
        case .reply: localized("回复", in: language)
        case .callBack: localized("回拨", in: language)
        }
    }

    /// "回复"输入框的占位字和发送按钮。
    public static func replyPlaceholder(in language: AppLanguage = .current) -> String {
        localized("短信", in: language)
    }

    public static func replySendButton(in language: AppLanguage = .current) -> String {
        localized("发送", in: language)
    }
}
