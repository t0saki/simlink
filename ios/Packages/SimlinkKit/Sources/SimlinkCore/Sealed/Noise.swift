import CryptoKit
import Foundation

// Noise_IK_25519_AESGCM_SHA256（Noise 规范 rev 34），只用 CryptoKit 实现。
// 线路约定见 docs/transport.md 第 4 节；两端共用的向量在 Tests/SimlinkCoreTests/Fixtures。
//
// 这里只有协议本身（CipherState / SymmetricState / HandshakeState），不碰网络。
// 发起方是手机；应答方也实现了，用于测试里在进程内跑一个假的 home。

/// 密封层（Noise 与 4.3 之后的各种编解码）的错误。来自网络的输入只会让这些函数抛错，不会崩溃。
public enum SealError: Error, Hashable, Sendable {
    /// 输入比声明的长度短。
    case truncated
    /// 长度超过协议或合理性上限。
    case tooLarge
    /// 结构不对（填充非零、JSON 不是对象、会话信息缺字段……）。
    case malformed(String)
    /// 首字节类型 v1 里没定义。
    case unknownType(UInt8)
    /// 密钥长度不对，或 DH 结果全零（对端给了低阶点）。
    case invalidKey
    /// AEAD 认证失败：密钥、nonce、AD 或密文任一不对。
    case decryptFailed
    /// 隐式计数器用到了 2^64-1（规范保留，不能再加密）。
    case nonceExhausted
    /// 握手消息顺序不对、长度不对，或这个握手状态已经失败作废。
    case handshakeFailed(String)
}

enum Noise {
    static let protocolName = "Noise_IK_25519_AESGCM_SHA256"
    static let dhLength = 32
    static let keyLength = 32
    static let hashLength = 32
    static let tagLength = 16
    /// 规范对单条消息的上限。只用于握手消息：传输消息按 4.3 的档位可以超过它（见 Go 侧报告）。
    static let maxHandshakeMessageLength = 65535

    /// prologue = ASCII `simlink/1/` + 通道名，握手因此绑定在具体入口上（4.1）。
    static func prologue(channel: String) -> Data {
        Data("simlink/1/\(channel)".utf8)
    }

    static func hash(_ parts: Data...) -> Data {
        var h = SHA256()
        for p in parts { h.update(data: p) }
        return Data(h.finalize())
    }

    static func hmac(key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    /// Noise 的 HKDF（第 4.3 节）：temp = HMAC(ck, ikm)，o1 = HMAC(temp, 0x01)，o2 = HMAC(temp, o1 ‖ 0x02)。
    /// 自己按 HMAC 写，不依赖 CryptoKit HKDF 在 info 为空时恰好等价这一点。
    static func hkdf(chainingKey: Data, inputKeyMaterial: Data) -> (Data, Data) {
        let temp = hmac(key: chainingKey, inputKeyMaterial)
        let o1 = hmac(key: temp, Data([0x01]))
        let o2 = hmac(key: temp, o1 + Data([0x02]))
        return (o1, o2)
    }

    static func publicKey(_ raw: Data) throws(SealError) -> Curve25519.KeyAgreement.PublicKey {
        guard raw.count == dhLength,
              let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
        else { throw .invalidKey }
        return key
    }

    static func privateKey(_ raw: Data) throws(SealError) -> Curve25519.KeyAgreement.PrivateKey {
        guard raw.count == dhLength,
              let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        else { throw .invalidKey }
        return key
    }

    /// X25519。结果全零（对端公钥是低阶点）时拒绝，规范允许这样做；CryptoKit 自己抛错也按同一种处理。
    static func dh(_ priv: Curve25519.KeyAgreement.PrivateKey, _ pub: Data) throws(SealError) -> Data {
        let key = try publicKey(pub)
        guard let secret = try? priv.sharedSecretFromKeyAgreement(with: key) else { throw .invalidKey }
        let bytes = secret.withUnsafeBytes { Data($0) }
        guard bytes.count == dhLength, bytes.contains(where: { $0 != 0 }) else { throw .invalidKey }
        return bytes
    }

    /// AESGCM 的 nonce：4 字节 0 ‖ 8 字节大端计数器（4.1）。
    static func nonce(_ n: UInt64) -> AES.GCM.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        for i in 0..<8 {
            bytes[4 + i] = UInt8(truncatingIfNeeded: n >> (56 - 8 * UInt64(i)))
        }
        // 12 字节一定合法。
        return try! AES.GCM.Nonce(data: bytes)
    }
}

// MARK: - CipherState

/// Noise 的 CipherState。同一把密钥既能按隐式计数器用（事件流、通话通道、握手内部），
/// 也能按显式 nonce 用（`x` 通道，请求之间没有顺序）。
struct NoiseCipherState: Sendable {
    let key: SymmetricKey
    /// 下一次隐式加/解密用的计数器。
    private(set) var counter: UInt64 = 0

    init(key: Data) {
        self.key = SymmetricKey(data: key)
    }

    /// 密钥原始字节，只给测试比对向量用。
    var keyData: Data { key.withUnsafeBytes { Data($0) } }

    // 显式 nonce：不读也不改计数器，可以在多个任务里同时用同一把密钥。

    func encrypt(nonce n: UInt64, ad: Data, plaintext: Data) throws(SealError) -> Data {
        // 2^64-1 是规范保留给 rekey 的，不能当 nonce。
        guard n != .max else { throw .nonceExhausted }
        guard let box = try? AES.GCM.seal(plaintext, using: key, nonce: Noise.nonce(n), authenticating: ad) else {
            throw .malformed("AES-GCM 加密失败")
        }
        var out = Data(capacity: plaintext.count + Noise.tagLength)
        out.append(box.ciphertext)
        out.append(box.tag)
        return out
    }

    func decrypt(nonce n: UInt64, ad: Data, ciphertext: Data) throws(SealError) -> Data {
        guard n != .max else { throw .nonceExhausted }
        guard ciphertext.count >= Noise.tagLength else { throw .decryptFailed }
        let split = ciphertext.endIndex - Noise.tagLength
        guard let box = try? AES.GCM.SealedBox(
            nonce: Noise.nonce(n), ciphertext: ciphertext[ciphertext.startIndex..<split], tag: ciphertext[split...]
        ), let plain = try? AES.GCM.open(box, using: key, authenticating: ad)
        else { throw .decryptFailed }
        return plain
    }

    // 隐式计数器：成功后才加 1，解密失败不推进（失败后调用方本来也要断开）。

    mutating func encrypt(ad: Data = Data(), plaintext: Data) throws(SealError) -> Data {
        let out = try encrypt(nonce: counter, ad: ad, plaintext: plaintext)
        counter += 1
        return out
    }

    mutating func decrypt(ad: Data = Data(), ciphertext: Data) throws(SealError) -> Data {
        let out = try decrypt(nonce: counter, ad: ad, ciphertext: ciphertext)
        counter += 1
        return out
    }
}

// MARK: - SymmetricState

struct NoiseSymmetricState: Sendable {
    private(set) var chainingKey: Data
    private(set) var h: Data
    private var cipher: NoiseCipherState?

    init(protocolName: String) {
        let name = Data(protocolName.utf8)
        // 名字不超过 HASHLEN 时右侧补 0，超过则取哈希。
        h = name.count <= Noise.hashLength
            ? name + Data(repeating: 0, count: Noise.hashLength - name.count)
            : Noise.hash(name)
        chainingKey = h
    }

    mutating func mixHash(_ data: Data) {
        h = Noise.hash(h, data)
    }

    mutating func mixKey(_ inputKeyMaterial: Data) {
        let (ck, temp) = Noise.hkdf(chainingKey: chainingKey, inputKeyMaterial: inputKeyMaterial)
        chainingKey = ck
        // HASHLEN 与密钥长度都是 32，不需要截断。
        cipher = NoiseCipherState(key: temp)
    }

    mutating func encryptAndHash(_ plaintext: Data) throws(SealError) -> Data {
        let out: Data
        if var c = cipher {
            out = try c.encrypt(ad: h, plaintext: plaintext)
            cipher = c
        } else {
            out = plaintext
        }
        mixHash(out)
        return out
    }

    mutating func decryptAndHash(_ ciphertext: Data) throws(SealError) -> Data {
        let out: Data
        if var c = cipher {
            out = try c.decrypt(ad: h, ciphertext: ciphertext)
            cipher = c
        } else {
            out = ciphertext
        }
        mixHash(ciphertext)
        return out
    }

    /// 返回 (发起方 → 应答方, 应答方 → 发起方) 两把密钥。
    func split() -> (NoiseCipherState, NoiseCipherState) {
        let (k1, k2) = Noise.hkdf(chainingKey: chainingKey, inputKeyMaterial: Data())
        return (NoiseCipherState(key: k1), NoiseCipherState(key: k2))
    }
}

// MARK: - HandshakeState（IK）

/// IK 模式的握手状态：`<- s`（预知应答方静态公钥），`-> e, es, s, ss`，`<- e, ee, se`。
///
/// 任何一步出错后这个状态就作废，之后的调用都抛 `.handshakeFailed`：失败的握手不能重用。
struct NoiseHandshake: Sendable {
    enum Role: Sendable { case initiator, responder }

    let role: Role
    private var symmetric: NoiseSymmetricState
    private let s: Curve25519.KeyAgreement.PrivateKey
    private var e: Curve25519.KeyAgreement.PrivateKey?
    /// 测试用：固定的临时私钥（向量需要），正常使用为 nil，现场生成。
    private var presetEphemeral: Curve25519.KeyAgreement.PrivateKey?
    private(set) var remoteStatic: Data?
    private var remoteEphemeral: Data?
    /// 0：等第一条消息；1：等第二条；2：完成。
    private var step = 0
    private var failed = false

    /// 握手第一条消息的最小长度：e(32) ‖ 加密的 s(32+16) ‖ 载荷 tag(16)。
    static let minMessage1Length = Noise.dhLength + Noise.dhLength + Noise.tagLength + Noise.tagLength
    /// 第二条：e(32) ‖ 载荷 tag(16)。
    static let minMessage2Length = Noise.dhLength + Noise.tagLength

    /// - Parameters:
    ///   - remoteStatic: 发起方必须给（home 的静态公钥）；应答方传 nil，从第一条消息里解出来。
    init(
        role: Role, prologue: Data, staticKey: Curve25519.KeyAgreement.PrivateKey,
        remoteStatic: Data? = nil, ephemeral: Curve25519.KeyAgreement.PrivateKey? = nil
    ) throws(SealError) {
        self.role = role
        s = staticKey
        presetEphemeral = ephemeral
        symmetric = NoiseSymmetricState(protocolName: Noise.protocolName)
        symmetric.mixHash(prologue)
        switch role {
        case .initiator:
            guard let remoteStatic else { throw .invalidKey }
            _ = try Noise.publicKey(remoteStatic)
            self.remoteStatic = remoteStatic
            symmetric.mixHash(remoteStatic)
        case .responder:
            symmetric.mixHash(staticKey.publicKey.rawRepresentation)
        }
    }

    var isComplete: Bool { step == 2 && !failed }

    /// 握手哈希 h。握手完成后两端相同，可用于通道绑定。
    var handshakeHash: Data { symmetric.h }

    /// 写下一条握手消息。发起方写第一条，应答方写第二条。
    mutating func writeMessage(payload: Data = Data()) throws(SealError) -> Data {
        guard !failed else { throw .handshakeFailed("握手已失败") }
        do throws(SealError) {
            let out: Data
            switch (role, step) {
            case (.initiator, 0): out = try writeMessage1(payload)
            case (.responder, 1): out = try writeMessage2(payload)
            default: throw SealError.handshakeFailed("现在不该本方发消息")
            }
            guard out.count <= Noise.maxHandshakeMessageLength else { throw SealError.tooLarge }
            step += 1
            return out
        } catch {
            failed = true
            throw error
        }
    }

    /// 读对方的下一条握手消息，返回解出的载荷。
    mutating func readMessage(_ message: Data) throws(SealError) -> Data {
        guard !failed else { throw .handshakeFailed("握手已失败") }
        do throws(SealError) {
            guard message.count <= Noise.maxHandshakeMessageLength else { throw SealError.tooLarge }
            let msg = Data(message) // 下标从 0 开始
            let payload: Data
            switch (role, step) {
            case (.responder, 0): payload = try readMessage1(msg)
            case (.initiator, 1): payload = try readMessage2(msg)
            default: throw SealError.handshakeFailed("现在不该收对方的消息")
            }
            step += 1
            return payload
        } catch {
            failed = true
            throw error
        }
    }

    /// 握手完成后得到两把传输密钥：(c2h, h2c)，即 (发起方 → 应答方, 应答方 → 发起方)。
    func split() throws(SealError) -> (c2h: NoiseCipherState, h2c: NoiseCipherState) {
        guard isComplete else { throw .handshakeFailed("握手还没完成") }
        let (a, b) = symmetric.split()
        return (a, b)
    }

    // MARK: 四个半步

    private mutating func makeEphemeral() -> Curve25519.KeyAgreement.PrivateKey {
        let key = presetEphemeral ?? Curve25519.KeyAgreement.PrivateKey()
        presetEphemeral = nil
        e = key
        return key
    }

    // -> e, es, s, ss
    private mutating func writeMessage1(_ payload: Data) throws(SealError) -> Data {
        guard let rs = remoteStatic else { throw .invalidKey }
        let e = makeEphemeral()
        let ePub = e.publicKey.rawRepresentation
        var out = ePub
        symmetric.mixHash(ePub)
        symmetric.mixKey(try Noise.dh(e, rs))
        out += try symmetric.encryptAndHash(s.publicKey.rawRepresentation)
        symmetric.mixKey(try Noise.dh(s, rs))
        out += try symmetric.encryptAndHash(payload)
        return out
    }

    private mutating func readMessage1(_ msg: Data) throws(SealError) -> Data {
        guard msg.count >= Self.minMessage1Length else { throw .truncated }
        let re = msg[0..<32]
        _ = try Noise.publicKey(re)
        remoteEphemeral = re
        symmetric.mixHash(re)
        symmetric.mixKey(try Noise.dh(s, re))
        let rs = try symmetric.decryptAndHash(msg[32..<80])
        remoteStatic = rs
        symmetric.mixKey(try Noise.dh(s, rs))
        return try symmetric.decryptAndHash(msg[80...])
    }

    // <- e, ee, se
    private mutating func writeMessage2(_ payload: Data) throws(SealError) -> Data {
        guard let re = remoteEphemeral, let rs = remoteStatic else { throw .handshakeFailed("缺对方密钥") }
        let e = makeEphemeral()
        let ePub = e.publicKey.rawRepresentation
        var out = ePub
        symmetric.mixHash(ePub)
        symmetric.mixKey(try Noise.dh(e, re))
        symmetric.mixKey(try Noise.dh(e, rs))
        out += try symmetric.encryptAndHash(payload)
        return out
    }

    private mutating func readMessage2(_ msg: Data) throws(SealError) -> Data {
        guard msg.count >= Self.minMessage2Length else { throw .truncated }
        guard let e else { throw .handshakeFailed("缺本方临时密钥") }
        let re = msg[0..<32]
        _ = try Noise.publicKey(re)
        remoteEphemeral = re
        symmetric.mixHash(re)
        symmetric.mixKey(try Noise.dh(e, re))
        symmetric.mixKey(try Noise.dh(s, re))
        return try symmetric.decryptAndHash(msg[32...])
    }
}
