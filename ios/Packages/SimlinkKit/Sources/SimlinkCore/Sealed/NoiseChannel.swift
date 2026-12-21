import CryptoKit
import Foundation
import Synchronization

/// 密封模式的三个入口（docs/transport.md 第 2 节）。通道名也进了 prologue，握手挪到别的入口会失败。
public enum SealedChannel: String, Sendable, CaseIterable {
    /// `{root}/x`：一问一答的密封请求。
    case requests = "x"
    /// `{root}/e`：密封事件流。
    case events = "e"
    /// `{root}/c`：通话通道（WebSocket）。
    case call = "c"
}

/// 密封模式的两把密钥：home 的静态公钥（配对链接的 `k`）、本设备的静态私钥（首次配对前生成）。
public struct SealedKeys: Hashable, Sendable {
    public let homePublicKey: Data
    public let devicePrivateKey: Data

    /// 两把都必须是 32 字节的 X25519 密钥，否则抛 `SealError.invalidKey`。
    public init(homePublicKey: Data, devicePrivateKey: Data) throws(SealError) {
        _ = try Noise.publicKey(homePublicKey)
        _ = try Noise.privateKey(devicePrivateKey)
        self.homePublicKey = Data(homePublicKey)
        self.devicePrivateKey = Data(devicePrivateKey)
    }

    /// 本设备的静态公钥（home 登记的设备身份）。
    public var devicePublicKey: Data {
        // init 里校验过，这里一定能解出来。
        ((try? Noise.privateKey(devicePrivateKey))?.publicKey.rawRepresentation) ?? Data()
    }

    /// 生成一把新的设备静态私钥（32 字节原始格式）。
    public static func generateDevicePrivateKey() -> Data {
        Curve25519.KeyAgreement.PrivateKey().rawRepresentation
    }

    var deviceKey: Curve25519.KeyAgreement.PrivateKey {
        get throws(SealError) { try Noise.privateKey(devicePrivateKey) }
    }
}

/// 发起方（手机）一侧的 Noise 握手，给不想了解 Noise 细节的传输层用（比如通话通道的 WebSocket 客户端）：
///
/// ```swift
/// let handshake = try NoiseChannelHandshake(credentials: credentials, channel: .call)
/// try await socket.send(.data(handshake.message1))
/// let session = try handshake.finish(message2: firstBinaryMessage)
/// try await socket.send(.data(try session.seal(CallChannelMessage.control(attach))))
/// ```
///
/// 握手第一条消息的载荷恒为空（它没有前向保密，见 8）。
public struct NoiseChannelHandshake: Sendable {
    public let channel: SealedChannel
    /// 要发给 home 的握手消息 1（`e`、`c` 通道直接发；`x` 通道前面再加 `0x01`）。
    public let message1: Data
    private let state: NoiseHandshake

    public init(keys: SealedKeys, channel: SealedChannel) throws(SealError) {
        try self.init(keys: keys, channel: channel, ephemeral: nil)
    }

    /// 从凭据建立。凭据不是密封模式（没有密钥）时抛 `SealError.invalidKey`。
    public init(credentials: Credentials, channel: SealedChannel) throws(SealError) {
        guard let keys = try credentials.sealedKeys() else { throw .invalidKey }
        try self.init(keys: keys, channel: channel)
    }

    /// `ephemeral` 只给测试向量用。
    init(keys: SealedKeys, channel: SealedChannel, ephemeral: Curve25519.KeyAgreement.PrivateKey?) throws(SealError) {
        var hs = try NoiseHandshake(
            role: .initiator, prologue: Noise.prologue(channel: channel.rawValue),
            staticKey: try keys.deviceKey, remoteStatic: keys.homePublicKey, ephemeral: ephemeral
        )
        message1 = try hs.writeMessage()
        state = hs
        self.channel = channel
    }

    /// 验证 home 的握手消息 2，得到传输会话。验证不过抛 `SealError`（这时应当断开）。
    /// 每个 `NoiseChannelHandshake` 只该 finish 一次；重连要新建握手。
    public func finish(message2: Data) throws(SealError) -> NoiseChannelSession {
        try finishReturningPayload(message2: message2).session
    }

    func finishReturningPayload(message2: Data) throws(SealError) -> (session: NoiseChannelSession, payload: Data) {
        let r = try finishRaw(message2: message2)
        return (NoiseChannelSession(send: r.c2h, receive: r.h2c, handshakeHash: r.handshakeHash), r.payload)
    }

    /// `x` 通道要按显式 nonce 用这两把密钥，所以直接拿 CipherState。
    func finishRaw(message2: Data) throws(SealError)
        -> (c2h: NoiseCipherState, h2c: NoiseCipherState, payload: Data, handshakeHash: Data)
    {
        var hs = state
        let payload = try hs.readMessage(message2)
        let (c2h, h2c) = try hs.split()
        return (c2h, h2c, payload, hs.handshakeHash)
    }
}

/// 握手之后的传输会话：两个方向各用 Noise 的隐式计数器，AD 为空（事件流 5.2、通话通道 6.1）。
///
/// 线程安全：发送和接收各有一把锁，可以在不同任务里同时收发。但同一方向的消息必须按调用顺序
/// 上线路（计数器在 `seal` 时就定了），所以同一方向的 `seal` + 发送要串行做。
/// 任何一次 `open` 失败都意味着顺序乱了或被篡改，调用方应断开整条连接，不要继续用这个会话。
public final class NoiseChannelSession: Sendable {
    private let sendState: Mutex<NoiseCipherState>
    private let receiveState: Mutex<NoiseCipherState>
    /// Noise 握手哈希，两端相同。
    public let handshakeHash: Data

    init(send: NoiseCipherState, receive: NoiseCipherState, handshakeHash: Data) {
        sendState = Mutex(send)
        receiveState = Mutex(receive)
        self.handshakeHash = handshakeHash
    }

    /// 加密一条发往 home 的消息（c2h）。
    public func seal(_ plaintext: Data) throws(SealError) -> Data {
        try sendState.withLock { s throws(SealError) in try s.encrypt(plaintext: plaintext) }
    }

    /// 解密一条来自 home 的消息（h2c）。失败时计数器不前进。
    public func open(_ ciphertext: Data) throws(SealError) -> Data {
        try receiveState.withLock { s throws(SealError) in try s.decrypt(ciphertext: ciphertext) }
    }

    /// 通话通道：编码并加密一条消息，结果就是一条 WebSocket 二进制消息。
    public func seal(_ message: CallChannelMessage) throws(SealError) -> Data {
        try seal(try message.encoded())
    }

    /// 通话通道：解密并解码一条 WebSocket 二进制消息。
    public func openCallMessage(_ ciphertext: Data) throws(SealError) -> CallChannelMessage {
        try CallChannelMessage(decoding: try open(ciphertext))
    }
}

// MARK: - 凭据

extension Credentials {
    /// 有 Noise 密钥（哪怕只有一把）就是密封模式。两把都没有是明文模式，和以前完全一样。
    public var isSealed: Bool { homePublicKey != nil || devicePrivateKey != nil }

    /// 密封模式的密钥。明文模式返回 nil；只有一把或密钥格式不对抛 `SealError.invalidKey`
    /// （凭据坏了，只能重新配对）。
    public func sealedKeys() throws(SealError) -> SealedKeys? {
        guard isSealed else { return nil }
        guard let homePublicKey, let devicePrivateKey else { throw .invalidKey }
        return try SealedKeys(homePublicKey: homePublicKey, devicePrivateKey: devicePrivateKey)
    }

    /// 密封通道的入口：`{root}/x`、`{root}/e`、`{root}/c`（https）。
    public func url(for channel: SealedChannel) -> URL {
        HTTPTransport.url(base: baseURL, [channel.rawValue])
    }

    /// 通话通道的 WebSocket 地址：密封模式 `{root}/c`，明文模式 `{root}/v1/call`（6.6），
    /// scheme 换成 ws / wss。明文模式下要带 `Authorization: Bearer` 头。
    public var callChannelURL: URL {
        let http = isSealed ? url(for: .call) : HTTPTransport.url(base: baseURL, ["v1", "call"])
        guard var c = URLComponents(url: http, resolvingAgainstBaseURL: false) else { return http }
        c.scheme = c.scheme?.lowercased() == "http" ? "ws" : "wss"
        return c.url ?? http
    }
}
