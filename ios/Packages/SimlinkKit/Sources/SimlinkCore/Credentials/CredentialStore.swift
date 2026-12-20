import Foundation
import Security
import Synchronization

/// 配对凭据的持久化。实现必须线程安全；调用都是同步的、很快。
public protocol CredentialStore: Sendable {
    /// 没配对过返回 nil。
    func load() throws -> Credentials?
    func save(_ credentials: Credentials) throws
    /// 删除凭据。本来就没有也不算错。
    func clear() throws
}

public enum CredentialStoreError: Error, Hashable, Sendable {
    /// Keychain 返回的错误码（`OSStatus`）。`-34018` 一般是缺 keychain 权限（签名/entitlement）。
    case keychain(status: Int32)
    /// 存着的数据解不出来（版本不兼容或损坏）。调用方一般应 `clear()` 后重新配对。
    case corruptData
}

/// 存在 Keychain 的通用密码项里，整份 `Credentials` 编成 JSON 放在一个条目中。
///
/// 可访问性是 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`：
/// 来电时 app 可能在锁屏状态下被 VoIP 推送唤醒，此时也必须能读到 token；
/// `ThisDeviceOnly` 保证不随备份迁移到别的设备（换机后重新配对）。
public struct KeychainCredentialStore: CredentialStore {
    public let service: String
    public let account: String
    /// 与通知服务扩展共享时填 keychain access group（含 Team ID 前缀）。
    public let accessGroup: String?

    public init(service: String, account: String = "gateway", accessGroup: String? = nil) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
    }

    public func load() throws -> Credentials? {
        var q = baseQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let data = out as? Data else { throw CredentialStoreError.corruptData }
            do {
                return try JSONDecoder().decode(Credentials.self, from: data)
            } catch {
                Log.keychain.error("凭据解码失败")
                throw CredentialStoreError.corruptData
            }
        case errSecItemNotFound:
            return nil
        default:
            Log.keychain.error("读取凭据失败：\(status)")
            throw CredentialStoreError.keychain(status: status)
        }
    }

    public func save(_ credentials: Credentials) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(credentials)
        } catch {
            throw CredentialStoreError.corruptData
        }
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(baseQuery() as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery()
            add.merge(attrs) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            Log.keychain.error("保存凭据失败：\(status)")
            throw CredentialStoreError.keychain(status: status)
        }
    }

    public func clear() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            Log.keychain.error("删除凭据失败：\(status)")
            throw CredentialStoreError.keychain(status: status)
        }
    }

    /// 定位这一个条目的查询。macOS 上也走 data protection keychain，行为与 iOS 一致。
    func baseQuery() -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup {
            q[kSecAttrAccessGroup as String] = accessGroup
        }
        return q
    }
}

/// 只存在内存里，用于测试和 SwiftUI 预览。
public final class InMemoryCredentialStore: CredentialStore {
    private let stored: Mutex<Credentials?>

    public init(_ credentials: Credentials? = nil) {
        stored = Mutex(credentials)
    }

    public func load() throws -> Credentials? {
        stored.withLock { $0 }
    }

    public func save(_ credentials: Credentials) throws {
        stored.withLock { $0 = credentials }
    }

    public func clear() throws {
        stored.withLock { $0 = nil }
    }
}
