import Foundation

/// 系统通知的类别（`UNNotificationCategory` 的标识），决定通知上有哪些操作按钮。
///
/// 服务端负载里不带 `category`（docs/api.md 5.2）：解密前不知道对端能不能回、有没有验证码，
/// 所以由通知服务扩展解密后按内容设置，app 启动时登记同一组标识。
/// 标识存在已送达的通知里，改名会让通知中心里的旧通知丢掉按钮，保持稳定。
public enum NotificationCategory: String, CaseIterable, Hashable, Sendable {
    /// 短信，对端有可回的号码：回复。
    case reply = "simlink.sms.reply"
    /// 短信里识别出验证码 / 取件码，对端有可回的号码：复制验证码、回复。
    case copyCodeAndReply = "simlink.sms.code-reply"
    /// 识别出验证码，但对端没有可回的号码（字母发件人、隐藏号码）：只能复制。
    case copyCode = "simlink.sms.code"
    /// 未接来电，有可拨的号码：回拨。
    case callBack = "simlink.call.missed"

    /// 按钮的顺序：复制在前，和 app 内横幅里验证码胶囊在前一致。
    public var actions: [NotificationActionID] {
        switch self {
        case .reply: [.reply]
        case .copyCodeAndReply: [.copyCode, .reply]
        case .copyCode: [.copyCode]
        case .callBack: [.callBack]
        }
    }

    /// 新短信：能回就带"回复"，有码就带"复制验证码"，都没有不设类别。
    public static func sms(peer: Peer, code: VerificationCode?) -> NotificationCategory? {
        switch (peer.hasDialableNumber, code != nil) {
        case (true, true): .copyCodeAndReply
        case (true, false): .reply
        case (false, true): .copyCode
        case (false, false): nil
        }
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
    /// 把验证码 / 取件码写进剪贴板，不打开 app。
    case copyCode = "simlink.copy-code"
    /// 打开 app，走统一拨号入口回拨。
    case callBack = "simlink.call-back"

    /// 按钮上的字。登记类别时按当时的语言取一次（改语言会重启 app）。
    public func title(in language: AppLanguage = .current) -> String {
        switch self {
        case .reply: localized("回复", in: language)
        case .copyCode: localized("复制验证码", in: language)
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

/// 通知服务扩展写进 userInfo、app 处理操作时读的字段。只在本机，不出设备。
public enum NotificationUserInfoKey {
    /// 识别出的验证码 / 取件码（`VerificationCode.code`）。
    public static let code = "code"
    /// 码的种类：`verification` 或 `pickup`。复制时据此决定要不要设过期（同 app 内的验证码胶囊）。
    public static let codeKind = "code_kind"
}

extension VerificationCode.Kind {
    /// 写进 userInfo 的取值（`NotificationUserInfoKey.codeKind`）。
    public var userInfoValue: String {
        switch self {
        case .verification: "verification"
        case .pickup: "pickup"
        }
    }

    /// 认不出时按验证码处理：复制时会设过期，宁可早点清掉。
    public init(userInfoValue: String?) {
        self = userInfoValue == "pickup" ? .pickup : .verification
    }
}
