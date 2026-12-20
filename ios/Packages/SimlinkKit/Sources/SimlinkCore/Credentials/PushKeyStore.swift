import Foundation
import Security
import Synchronization

/// app 与通知服务扩展共享的推送密钥（配对时下发的 `push_key`）。
///
/// 只放这一个值：bearer token 等凭据留在 app 自己的 Keychain 访问组里（`KeychainCredentialStore`），扩展读不到。
public protocol PushKeyStore: Sendable {
    /// 存着的 `push_key`（标准 base64，原样）；没有返回 nil。
    func load() throws -> String?
    /// 写入（已有则覆盖）。同一个值重复写是幂等的。
    func save(_ pushKey: String) throws
    /// 删除。本来就没有也不算错。
    func clear() throws
}

/// 存在共享 Keychain 访问组里的通用密码项。
///
/// - 读写都显式指定 `kSecAttrAccessGroup`：app 的 `keychain-access-groups` 第一项是它自己的组（新建条目的默认组），
///   不指定的话会写进 app 自己的组，扩展就读不到了。
/// - 可访问性 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`：锁屏时扩展也要能解密；不随备份迁移。
public struct KeychainPushKeyStore: PushKeyStore {
    /// 带 Team ID 前缀的完整组名，运行时从 Info.plist 读（见 `sharedAccessGroup(in:)`）。
    public let accessGroup: String
    public let service: String
    public let account: String

    public init(accessGroup: String, service: String = "simlink.push-key", account: String = "gateway") {
        self.accessGroup = accessGroup
        self.service = service
        self.account = account
    }

    public static let infoPlistKey = "SimlinkSharedKeychainGroup"

    /// Info.plist 里由构建设置展开出来的共享访问组名（`$(AppIdentifierPrefix)$(SIMLINK_BUNDLE_ID).shared`）。
    /// Team ID 只在构建时进包，不写进源码和入库的配置。
    /// 缺失、为空或没展开（还带着 `$(`）时返回 nil：不共享，扩展只显示占位文案。
    public static func sharedAccessGroup(in bundle: Bundle = .main) -> String? {
        guard let group = bundle.object(forInfoDictionaryKey: infoPlistKey) as? String,
              !group.isEmpty, !group.contains("$(") else { return nil }
        return group
    }

    public func load() throws -> String? {
        var q = baseQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let data = out as? Data, let key = String(data: data, encoding: .utf8) else {
                throw CredentialStoreError.corruptData
            }
            return key
        case errSecItemNotFound:
            return nil
        default:
            Log.keychain.error("读取推送密钥失败：\(status)")
            throw CredentialStoreError.keychain(status: status)
        }
    }

    public func save(_ pushKey: String) throws {
        let attrs: [String: Any] = [
            kSecValueData as String: Data(pushKey.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(baseQuery() as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery()
            add.merge(attrs) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            Log.keychain.error("保存推送密钥失败：\(status)")
            throw CredentialStoreError.keychain(status: status)
        }
    }

    public func clear() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            Log.keychain.error("删除推送密钥失败：\(status)")
            throw CredentialStoreError.keychain(status: status)
        }
    }

    func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}

/// 只存在内存里，用于测试。
public final class InMemoryPushKeyStore: PushKeyStore {
    private let stored: Mutex<String?>

    public init(_ pushKey: String? = nil) {
        stored = Mutex(pushKey)
    }

    public func load() throws -> String? {
        stored.withLock { $0 }
    }

    public func save(_ pushKey: String) throws {
        stored.withLock { $0 = pushKey }
    }

    public func clear() throws {
        stored.withLock { $0 = nil }
    }
}
