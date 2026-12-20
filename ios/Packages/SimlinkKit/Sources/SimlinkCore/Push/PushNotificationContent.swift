import CryptoKit
import Foundation

/// 加密推送的明文（docs/api.md 5.2 新短信、5.3 未接来电）。
public struct PushPlaintext: Decodable, Hashable, Sendable {
    /// 服务端建议的标题。扩展不用它（换成联系人名或格式化后的号码），只是协议里有。
    public var title: String
    public var body: String
    public var peer: PeerID
    /// 短信 ID 或通话 ID，和推送外层的 `id` / `call_id` 相同。
    public var id: String
    public var ts: Int64
    /// 负载超过 4 KB 时服务端截断了 `body`。
    public var truncated: Bool

    enum CodingKeys: String, CodingKey {
        case title, body, peer, id, ts, truncated
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title)
        body = try c.decode(String.self, forKey: .body)
        peer = try c.decode(PeerID.self, forKey: .peer)
        id = try c.decode(String.self, forKey: .id)
        ts = try c.decode(Int64.self, forKey: .ts)
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }
}

/// 通知服务扩展收到的新短信 / 未接来电推送，解密后要显示成什么样。纯函数，不碰系统框架。
public struct PushNotificationContent: Hashable, Sendable {
    public var title: String
    /// 空串表示不设副标题。
    public var subtitle: String
    public var body: String
    /// 同一个对端的通知分到一组。由 `peer` 派生（见 `PushCipher.threadIdentifier`），不含明文号码。
    public var threadIdentifier: String
    /// 要写回通知 userInfo 的字段：`peer`，点开通知时据此打开那个会话（见 `NotificationDestination`）；
    /// 识别出验证码时还有码和它的种类（`NotificationUserInfoKey`），给"复制验证码"用。
    public var userInfo: [String: String]
    /// 通知上有哪些操作按钮；nil 表示不设类别。
    public var category: NotificationCategory?

    public init(
        title: String, subtitle: String, body: String, threadIdentifier: String, userInfo: [String: String],
        category: NotificationCategory? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.threadIdentifier = threadIdentifier
        self.userInfo = userInfo
        self.category = category
    }

    /// 支持的推送负载版本（所有负载都带 `"v": 1`）。
    static let supportedVersion: Int64 = 1

    /// 解密并排版。版本不认识、不是短信 / 未接来电、缺 `enc`、解密失败、明文字段缺失、
    /// 明文里的 ID 和外层对不上，都返回 nil：扩展保持服务端给的占位文案。
    ///
    /// - Parameter language: 标题、副标题里固定文案的语言；扩展进程里默认跟随系统。
    /// - Parameter contactName: 按号码查联系人姓名；只对有号码的对端调用（字母发件人、隐藏号码不查）。
    public static func make(
        userInfo: [AnyHashable: Any], key: SymmetricKey, language: AppLanguage = .current,
        contactName: (PeerID) -> String?
    ) -> PushNotificationContent? {
        guard VoIPCallPush.integer(userInfo["v"]) == supportedVersion,
              let enc = userInfo["enc"] as? String else { return nil }
        let kind = RemoteNotificationKind(userInfo: userInfo)
        // GCM 没有 AAD，密文本身不绑定是哪条推送：核对明文里的 ID 和外层一致，防止把别的推送的 enc 挪过来。
        let outerID: String?
        switch kind {
        case .sms: outerID = userInfo["id"] as? String
        case .missedCall: outerID = (userInfo["call_id"] as? String).flatMap(VoIPCallPush.canonicalCallID)
        case .other: return nil
        }
        guard let outerID, let data = PushCipher.open(enc, key: key),
              let plain = try? JSONDecoder().decode(PushPlaintext.self, from: data) else { return nil }
        let innerID = kind == .missedCall ? VoIPCallPush.canonicalCallID(plain.id) : plain.id
        guard innerID == outerID else { return nil }
        return make(kind: kind, plain: plain, key: key, language: language, contactName: contactName)
    }

    static func make(
        kind: RemoteNotificationKind, plain: PushPlaintext, key: SymmetricKey, language: AppLanguage,
        contactName: (PeerID) -> String?
    ) -> PushNotificationContent? {
        let peer = Peer(plain.peer)
        let name = peer.hasDialableNumber
            ? contactName(plain.peer)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            : nil
        let who = name ?? peer.displayNumber(in: language)
        let thread = PushCipher.threadIdentifier(peer: plain.peer, key: key)
        switch kind {
        case .sms:
            let code = VerificationCode.detect(in: plain.body)
            var userInfo = ["peer": plain.peer]
            if let code {
                userInfo[NotificationUserInfoKey.code] = code.code
                userInfo[NotificationUserInfoKey.codeKind] = code.kind.userInfoValue
            }
            return PushNotificationContent(
                title: who,
                subtitle: code.map { PushNotificationText.code($0, in: language) } ?? "",
                body: plain.truncated ? plain.body + PushNotificationText.truncationMark : plain.body,
                threadIdentifier: thread,
                userInfo: userInfo,
                category: .sms(peer: peer, code: code))
        case .missedCall:
            return PushNotificationContent(
                title: PushNotificationText.missedCallTitle(in: language),
                subtitle: "",
                body: who,
                threadIdentifier: thread,
                userInfo: ["peer": plain.peer],
                category: .missedCall(peer: peer))
        case .other:
            return nil
        }
    }
}

/// 通知里用户看得到的文案，集中在这里。
/// 号码的叫法（"未知号码"）沿用 `Peer.displayNumber`，验证码的叫法沿用 `VerificationCode.Kind.label`，与 app 内一致。
public enum PushNotificationText {
    public static var missedCallTitle: String { missedCallTitle(in: .current) }

    public static func missedCallTitle(in language: AppLanguage) -> String {
        localized("未接来电", in: language)
    }

    /// 正文被服务端截断时接在末尾。
    public static let truncationMark = "…"

    /// 副标题里突出验证码：`验证码 482913`、`取件码 3-2-1047`（英文 `Code 482913`）。
    public static func code(_ code: VerificationCode, in language: AppLanguage = .current) -> String {
        "\(code.kind.label(in: language)) \(code.code)"
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
