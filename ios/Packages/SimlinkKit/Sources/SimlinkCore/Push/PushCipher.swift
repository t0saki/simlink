import CryptoKit
import Foundation

/// 推送正文加密（docs/api.md 5.4）：AES-256-GCM，无 AAD，`enc = base64(nonce(12) ‖ ciphertext ‖ tag(16))`。
///
/// 密钥是配对时下发的 `push_key`。正文、号码不经 Apple 明文传，由通知服务扩展解密。
public enum PushCipher {
    static let keyByteCount = 32
    static let nonceByteCount = 12
    static let tagByteCount = 16

    /// `push_key`（标准 base64）→ 密钥。解不出来或不是 32 字节返回 nil。
    public static func key(fromBase64 pushKey: String) -> SymmetricKey? {
        guard let data = Data(base64Encoded: pushKey), data.count == keyByteCount else { return nil }
        return SymmetricKey(data: data)
    }

    /// 解密 `enc`。base64 不合法、长度不够、密钥不对、密文或 tag 被改过，都返回 nil。
    public static func open(_ enc: String, key: SymmetricKey) -> Data? {
        guard let combined = Data(base64Encoded: enc), combined.count >= nonceByteCount + tagByteCount,
              let box = try? AES.GCM.SealedBox(combined: combined) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }

    /// 加密成 `enc`。app 不加密，只给测试（和 mock 共用的固定向量）用；nonce 必须每条随机。
    static func seal(_ plaintext: Data, key: SymmetricKey, nonce: AES.GCM.Nonce = AES.GCM.Nonce()) throws -> String {
        // 12 字节 nonce 时 combined 一定有值。
        guard let combined = try AES.GCM.seal(plaintext, using: key, nonce: nonce).combined else {
            throw CryptoKitError.incorrectParameterSize
        }
        return combined.base64EncodedString()
    }

    /// 通知分组键：`HMAC-SHA256(push_key, peer)` 的前 16 个十六进制字符，与服务端填的 `thread-id` 相同（5.2）。
    /// 同一个对端稳定不变，又不含明文号码。
    public static func threadIdentifier(peer: PeerID, key: SymmetricKey) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(peer.utf8), using: key)
        return Data(mac).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
