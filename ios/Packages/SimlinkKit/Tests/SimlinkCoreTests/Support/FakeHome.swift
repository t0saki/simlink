import CryptoKit
import Foundation
import Synchronization
@testable import SimlinkCore

/// 进程内的假 home + edge：挂在 `HTTPStub` 上，用 SimlinkCore 自己的 Noise 应答方实现
/// `{root}/x`（握手、密封请求、会话未知）和 `{root}/e`（密封事件流）。
///
/// 行为按 docs/transport.md：未登记的设备公钥只能在 `x` 通道调 `POST /v1/pair`，别的一律内层 401，
/// `e` 通道直接关闭；`x` 会话按 sid 存在内存里，每个会话有重放检查。
final class FakeHome: Sendable {
    /// 解开后的内层请求，交给测试的 handler。
    struct Request: Sendable {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
        var devicePublicKey: Data
        var sid: Data
        var n: UInt64
    }

    struct Reply: Sendable {
        var status: Int
        var body: Data

        static func json(_ status: Int, _ text: String) -> Reply {
            Reply(status: status, body: Data(text.utf8))
        }

        static func empty(_ status: Int = 204) -> Reply {
            Reply(status: status, body: Data())
        }
    }

    typealias Handler = @Sendable (Request) -> Reply

    /// 根地址里的 phone-secret（假的）。
    static let secretPath = "/a/phone-secret"
    static let pairCode = "pair-code-1"

    let core: Core
    let stub: HTTPStub

    init(handler: @escaping Handler = { _ in .json(200, Fixtures.status) }) {
        let core = Core(handler: handler)
        self.core = core
        stub = HTTPStub { core.respond($0) }
    }

    var homeKey: Curve25519.KeyAgreement.PrivateKey { core.homeKey }
    var homePublicKey: Data { core.homeKey.publicKey.rawRepresentation }
    var baseURL: URL { URL(string: "https://\(stub.host)\(Self.secretPath)")! }

    func link(code: String = FakeHome.pairCode) -> PairingLink {
        PairingLink(baseURL: baseURL, code: code, homePublicKey: homePublicKey)
    }

    /// 已配对好的密封凭据（设备公钥已登记）。
    func makeCredentials(token: String = "tok-sealed") -> Credentials {
        let device = SealedKeys.generateDevicePrivateKey()
        let pub = (try? SealedKeys(homePublicKey: homePublicKey, devicePrivateKey: device))?.devicePublicKey ?? Data()
        core.state.withLock { _ = $0.devices.insert(pub) }
        return Credentials(
            baseURL: baseURL, deviceID: "d_sealed", token: token, pushKey: "a2V5",
            homePublicKey: homePublicKey, devicePrivateKey: device
        )
    }

    func client(_ credentials: Credentials) -> HTTPGatewayClient {
        HTTPGatewayClient(credentials: credentials, session: HTTPStub.session)
    }

    // MARK: - 调整行为

    func setHandler(_ h: @escaping Handler) { core.state.withLock { $0.handler = h } }
    /// 返回非 nil 时代替正常处理（模拟 edge 自己的 404/503……）。参数是入口名 `x` / `e`。
    func setOuter(_ f: (@Sendable (String) -> StubResponse?)?) { core.state.withLock { $0.outer = f } }
    /// home 重启：所有会话作废。
    func forgetSessions() { core.state.withLock { $0.sessions.removeAll() } }
    func setAlwaysSessionUnknown(_ v: Bool) { core.state.withLock { $0.alwaysSessionUnknown = v } }
    func setGarbleResponses(_ v: Bool) { core.state.withLock { $0.garbleResponses = v } }
    func setHandshakeDelay(_ v: TimeInterval) { core.state.withLock { $0.handshakeDelay = v } }
    /// 事件流的内容（不含末尾空行）、要篡改的块、要丢掉的块（模拟乱序/丢块）。
    func setEvents(_ events: [String], corrupt: Int? = nil, drop: Int? = nil) {
        core.state.withLock {
            $0.events = events
            $0.corruptEvent = corrupt
            $0.dropEvent = drop
        }
    }
    /// 用另一把静态私钥回握手（手机验证 msg2 必然失败）。
    func setImpostor(_ v: Bool) { core.state.withLock { $0.impostor = v } }
    /// `x` 握手回复里的 ttl（秒）。
    func setTTL(_ v: Int) { core.state.withLock { $0.ttl = v } }

    // MARK: - 观察

    var registeredDevices: Set<Data> { core.state.withLock { $0.devices } }
    var xHandshakes: Int { core.state.withLock { $0.xHandshakes } }
    var eHandshakes: Int { core.state.withLock { $0.eHandshakes } }
    /// 带 0x02 的密封请求次数（含被回"会话未知"的）。
    var sealedRequests: Int { core.state.withLock { $0.sealedRequests } }
    var innerRequests: [Request] { core.state.withLock { $0.inner } }
    var outerRequests: [URLRequest] { stub.requests }

    // MARK: - 实现

    final class Core: Sendable {
        struct Session {
            var sid: Data
            var c2h: NoiseCipherState
            var h2c: NoiseCipherState
            var device: Data
            var seen: Set<UInt64> = []
        }

        struct State {
            var handler: Handler
            var outer: (@Sendable (String) -> StubResponse?)?
            var sessions: [Data: Session] = [:]
            var devices: Set<Data> = []
            var alwaysSessionUnknown = false
            var garbleResponses = false
            var handshakeDelay: TimeInterval = 0
            var events: [String] = []
            var corruptEvent: Int?
            var dropEvent: Int?
            var impostor = false
            var ttl = 43200
            var xHandshakes = 0
            var eHandshakes = 0
            var sealedRequests = 0
            var inner: [Request] = []
        }

        let homeKey = Curve25519.KeyAgreement.PrivateKey()
        let impostorKey = Curve25519.KeyAgreement.PrivateKey()
        let state: Mutex<State>

        init(handler: @escaping Handler) {
            state = Mutex(State(handler: handler))
        }

        func respond(_ r: URLRequest) -> Result<StubResponse, URLError> {
            let path = r.url?.path() ?? ""
            let body = r.httpBody ?? Data()
            for channel in ["x", "e"] where path == FakeHome.secretPath + "/" + channel {
                // edge：方法不对一律 404。
                guard r.httpMethod == "POST" else { return .success(.empty(404)) }
                if let outer = state.withLock({ $0.outer }), let resp = outer(channel) {
                    return .success(resp)
                }
                return .success(channel == "x" ? x(body) : e(body))
            }
            return .success(.empty(404))
        }

        private func binary(_ data: Data) -> StubResponse {
            StubResponse(status: 200, headers: ["Content-Type": "application/octet-stream"], chunks: [data])
        }

        private func responderKey() -> Curve25519.KeyAgreement.PrivateKey {
            state.withLock { $0.impostor } ? impostorKey : homeKey
        }

        // MARK: x

        private func x(_ body: Data) -> StubResponse {
            guard let parsed = try? XChannel.parseRequest(body) else { return .empty(400) }
            switch parsed {
            case .handshake(let msg1):
                return xHandshake(msg1)
            case .sealed(let sid, let n, let ct):
                return xRequest(sid: sid, n: n, ciphertext: ct)
            }
        }

        private func xHandshake(_ msg1: Data) -> StubResponse {
            let (delay, ttl) = state.withLock { s -> (TimeInterval, Int) in
                s.xHandshakes += 1
                return (s.handshakeDelay, s.ttl)
            }
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            do {
                var hs = try NoiseHandshake(
                    role: .responder, prologue: Noise.prologue(channel: "x"), staticKey: responderKey()
                )
                guard try hs.readMessage(msg1).isEmpty, let device = hs.remoteStatic else { return binary(Data()) }
                var sid = Data(count: 8)
                for i in 0..<8 { sid[i] = UInt8.random(in: 0...255) }
                let msg2 = try hs.writeMessage(payload: XChannel.SessionInfo(sid: sid, ttl: ttl).json())
                let (c2h, h2c) = try hs.split()
                state.withLock { $0.sessions[sid] = Session(sid: sid, c2h: c2h, h2c: h2c, device: device) }
                return binary(msg2)
            } catch {
                // 握手不过：home 直接关掉流，edge 转成空响应。
                return binary(Data())
            }
        }

        private func xRequest(sid: Data, n: UInt64, ciphertext: Data) -> StubResponse {
            let unknown = binary(XChannel.sessionUnknownBody)
            let lookup = state.withLock { s -> (Session, Bool, Handler, Bool)? in
                s.sealedRequests += 1
                guard !s.alwaysSessionUnknown, let session = s.sessions[sid], !session.seen.contains(n) else { return nil }
                return (session, s.devices.contains(session.device), s.handler, s.garbleResponses)
            }
            guard let (session, registered, handler, garble) = lookup else { return unknown }
            // 先认证再记入重放窗口：伪造的请求不能污染窗口。
            guard let frame = try? session.c2h.decrypt(nonce: n, ad: XChannel.requestAD(sid: sid), ciphertext: ciphertext),
                  let envelope = try? SealedFrame.unpad(frame),
                  let (header, reqBody) = try? SealedEnvelope.decodeRequest(envelope)
            else { return unknown }
            state.withLock { _ = $0.sessions[sid]?.seen.insert(n) }

            let request = Request(
                method: header.method, path: header.path, headers: header.headers ?? [:], body: reqBody,
                devicePublicKey: session.device, sid: sid, n: n
            )
            state.withLock { $0.inner.append(request) }

            let reply: Reply
            if !registered && !(header.method == "POST" && header.path == "/v1/pair") {
                reply = .json(401, #"{"error": {"code": "unauthorized", "message": "unknown device"}}"#)
            } else if header.method == "POST" && header.path == "/v1/pair" {
                reply = pair(request)
            } else {
                reply = handler(request)
            }

            guard let content = try? SealedEnvelope.encodeResponse(
                .init(status: reply.status, headers: ["content-type": "application/json; charset=utf-8"]), body: reply.body
            ), var sealed = try? XChannel.sealResponse(h2c: session.h2c, sid: sid, n: n, content: content)
            else { return .empty(500) }
            if garble { sealed[sealed.count / 2] ^= 0x01 }
            return binary(sealed)
        }

        private func pair(_ r: Request) -> Reply {
            struct Body: Decodable { var code: String }
            guard let b = try? JSONDecoder().decode(Body.self, from: r.body), b.code == FakeHome.pairCode else {
                return .json(400, #"{"error": {"code": "bad_code", "message": "bad code"}}"#)
            }
            state.withLock { _ = $0.devices.insert(r.devicePublicKey) }
            return .json(200, Fixtures.pair)
        }

        // MARK: e

        private func e(_ msg1: Data) -> StubResponse {
            let (events, corrupt, drop) = state.withLock { s in
                s.eHandshakes += 1
                return (s.events, s.corruptEvent, s.dropEvent)
            }
            do {
                var hs = try NoiseHandshake(
                    role: .responder, prologue: Noise.prologue(channel: "e"), staticKey: responderKey()
                )
                guard try hs.readMessage(msg1).isEmpty, let device = hs.remoteStatic,
                      state.withLock({ $0.devices.contains(device) })
                else { return binary(Data()) } // 未登记的设备：直接关闭
                let msg2 = try hs.writeMessage()
                var (_, h2c) = try hs.split()
                var chunks = [ChunkDecoder.encode(msg2)]
                for (i, text) in events.enumerated() {
                    var ct = try h2c.encrypt(plaintext: SealedFrame.pad(Data(text.utf8)))
                    if i == corrupt { ct[ct.count - 1] ^= 0x01 }
                    if i == drop { continue }
                    chunks.append(ChunkDecoder.encode(ct))
                }
                return StubResponse(status: 200, headers: ["Content-Type": "application/octet-stream"], chunks: chunks)
            } catch {
                return binary(Data())
            }
        }
    }
}

extension XChannel {
    static var sessionUnknownBody: Data { Data([sessionUnknown]) }
}
