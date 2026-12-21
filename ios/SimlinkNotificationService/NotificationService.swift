import Contacts
import CryptoKit
import Foundation
import SimlinkCore
import UserNotifications
import os

/// 新短信、未接来电推送的通知服务扩展（docs/api.md 5.2–5.4）：解密 `enc`，把占位文案换成发件人和正文，
/// 验证码放进副标题，号码换成联系人姓名，按内容设通知类别（回复、回拨）。
///
/// 任何一步失败都原样交出服务端给的占位文案。日志里不出现正文、号码、密钥。
/// 扩展进程内存上限很低，只链 `SimlinkCore`，不碰本地库。
///
/// 显式 `nonisolated`：这个文件也编进 app 的单元测试（那边默认 MainActor 隔离），两边的隔离要一致。
nonisolated final class NotificationService: UNNotificationServiceExtension {
    /// 取推送密钥、按号码查联系人。单元测试里换掉，不碰 Keychain 和通讯录。
    var loadKey: () -> SymmetricKey? = NotificationService.loadSharedKey
    var contactName: (PeerID) -> String? = ContactLookup.name
    /// 标题、副标题里固定文案的语言，跟随系统。单元测试里固定，不受模拟器语言影响。
    var language = AppLanguage.current

    // 系统可能在另一个线程上调 serviceExtensionTimeWillExpire，和 didReceive 抢着交结果，用锁保证只交一次。
    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    /// 到目前为止最好的结果：先是原始占位内容，解密成功后换成不带联系人名的版本。时间到了交出这个。
    private var bestContent: UNNotificationContent?

    private static let log = Logger(subsystem: "Simlink", category: "notification-service")

    override func didReceive(
        _ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        lock.withLock {
            self.contentHandler = contentHandler
            bestContent = request.content
        }
        let original = request.content
        let kind = RemoteNotificationKind(userInfo: original.userInfo)
        guard kind != .other else { return deliver() }
        guard let key = loadKey() else { return deliver() }

        // 先不查通讯录排一版：通讯录查询慢、到期被系统叫停时，至少交出解密后的号码和正文。
        guard let decrypted = PushNotificationContent.make(
            userInfo: original.userInfo, key: key, language: language, contactName: { _ in nil })
        else {
            Self.log.error("推送解不开或字段不对，保留占位文案")
            return deliver()
        }
        let withoutName = Self.apply(decrypted, to: original)
        lock.withLock { bestContent = withoutName }

        let named = PushNotificationContent.make(
            userInfo: original.userInfo, key: key, language: language, contactName: contactName)
        deliver(named.map { Self.apply($0, to: original) } ?? withoutName)
        Self.log.info("已解密：\(kind == .sms ? "短信" : "未接来电", privacy: .public)")
    }

    override func serviceExtensionTimeWillExpire() {
        Self.log.error("处理超时，交出当前结果")
        deliver()
    }

    /// 交出结果，只交一次。`content` 为 nil 时交出目前最好的结果。
    private func deliver(_ content: UNNotificationContent? = nil) {
        let (handler, best) = lock.withLock {
            defer { contentHandler = nil }
            return (contentHandler, bestContent)
        }
        guard let handler, let result = content ?? best else { return }
        handler(result)
    }

    // MARK: - 内部

    static func apply(_ content: PushNotificationContent, to original: UNNotificationContent) -> UNNotificationContent {
        guard let mutable = original.mutableCopy() as? UNMutableNotificationContent else { return original }
        mutable.title = content.title
        mutable.subtitle = content.subtitle
        mutable.body = content.body
        mutable.threadIdentifier = content.threadIdentifier
        // 服务端负载里不带 category：能不能回、能不能拨要解密后才知道。
        if let category = content.category { mutable.categoryIdentifier = category.rawValue }
        var userInfo = mutable.userInfo
        for (key, value) in content.userInfo { userInfo[key] = value }
        mutable.userInfo = userInfo
        return mutable
    }

    /// 从和 app 共享的 Keychain 访问组里读 `push_key`。app 每次启动恢复会话、配对成功时写入，解除配对时删掉。
    static func loadSharedKey() -> SymmetricKey? {
        guard let group = KeychainPushKeyStore.sharedAccessGroup() else {
            log.error("Info.plist 里没有共享 Keychain 访问组")
            return nil
        }
        do {
            guard let pushKey = try KeychainPushKeyStore(accessGroup: group).load() else {
                // 没配对，或者升级后 app 还没启动过（还没把密钥写进共享组）。
                log.info("共享 Keychain 里没有推送密钥")
                return nil
            }
            guard let key = PushCipher.key(fromBase64: pushKey) else {
                log.error("推送密钥格式不对")
                return nil
            }
            return key
        } catch {
            log.error("读取推送密钥失败：\(String(describing: error), privacy: .public)")
            return nil
        }
    }
}

/// 按号码单条查联系人姓名。沿用 app 的通讯录授权，没授权就不查；不枚举整个通讯录。
nonisolated enum ContactLookup {
    static func name(for peer: PeerID) -> String? {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard status == .authorized || status == .limited else { return nil }
        let store = CNContactStore()
        let keys: [any CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactOrganizationNameKey as NSString,
        ]
        for number in candidates(for: peer) {
            let predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: number))
            guard let contact = try? store.unifiedContacts(matching: predicate, keysToFetch: keys).first else { continue }
            // 和 app 的通讯录索引同一个口径：全名，没有就用公司名。
            let fullName = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
            let name = fullName.isEmpty ? contact.organizationName : fullName
            if !name.isEmpty { return name }
        }
        return nil
    }

    /// 通讯录里多半存的是不带 +86 的写法（`138 0013 8000`、`021 5888 1234`），网关给的是 E.164，都试一下。
    static func candidates(for peer: PeerID) -> [String] {
        var out = [peer]
        let parsed = Peer(peer)
        if let national = parsed.nationalDigits {
            out.append(national)
            // 400 / 800 没有区号，不补长途冠字。
            if parsed.kind == .landline, !national.hasPrefix("0"), !national.hasPrefix("400"), !national.hasPrefix("800") {
                out.append("0" + national)
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }
}
