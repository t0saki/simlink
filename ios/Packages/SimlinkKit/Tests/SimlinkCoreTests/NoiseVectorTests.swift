import CryptoKit
import Foundation
import Testing
@testable import SimlinkCore

// 两份向量：
// - noise-official-vectors.json：上游 cacophony、snow 对 Noise_IK_25519_AESGCM_SHA256 的公开向量（原样摘出，
//   来源和许可证在文件的 sources 里），由 gateway/internal/noise/testdata/official-vectors.json 复制而来。
// - noise-vectors.json：Go 侧生成的跨语言向量（结构见 gateway/internal/noise/testdata/README.md），
//   与 gateway/internal/noise/testdata/vectors.json 逐字节相同。Swift 这边必须逐字节对上。

enum VectorFile {
    static func load<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }
}

func hex(_ s: String) throws -> Data {
    try #require(Data(hex: s), "不是合法的 hex：\(s.prefix(16))…")
}

func privateKey(_ s: String) throws -> Curve25519.KeyAgreement.PrivateKey {
    try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(s))
}

// MARK: - 官方向量

struct OfficialVectors: Decodable {
    struct Message: Decodable {
        var payload: String
        var ciphertext: String
    }

    struct Vector: Decodable {
        var source: String
        var protocol_name: String
        var init_prologue: String
        var init_static: String
        var init_ephemeral: String
        var init_remote_static: String
        var resp_prologue: String
        var resp_static: String
        var resp_ephemeral: String
        var handshake_hash: String?
        var messages: [Message]
    }

    var vectors: [Vector]
}

@Suite("Noise 官方向量")
struct OfficialNoiseVectorTests {
    static let vectors: [OfficialVectors.Vector] = (try? VectorFile.load("noise-official-vectors", as: OfficialVectors.self).vectors) ?? []

    @Test func fileHasBothSources() {
        #expect(Self.vectors.map(\.source).sorted() == ["cacophony", "snow"])
    }

    /// 用固定的临时密钥同时驱动两端，逐字节比对每条握手消息、握手哈希和全部传输密文。
    @Test(arguments: vectors.map(\.source))
    func vector(source: String) throws {
        let v = try #require(Self.vectors.first { $0.source == source })
        #expect(v.protocol_name == Noise.protocolName)

        var initiator = try NoiseHandshake(
            role: .initiator, prologue: hex(v.init_prologue), staticKey: privateKey(v.init_static),
            remoteStatic: hex(v.init_remote_static), ephemeral: privateKey(v.init_ephemeral)
        )
        var responder = try NoiseHandshake(
            role: .responder, prologue: hex(v.resp_prologue), staticKey: privateKey(v.resp_static),
            ephemeral: privateKey(v.resp_ephemeral)
        )

        // IK 两条握手消息。
        let m0 = v.messages[0], m1 = v.messages[1]
        let msg1 = try initiator.writeMessage(payload: hex(m0.payload))
        #expect(msg1 == (try hex(m0.ciphertext)))
        #expect(try responder.readMessage(msg1) == hex(m0.payload))
        #expect(responder.remoteStatic == (try privateKey(v.init_static)).publicKey.rawRepresentation)

        let msg2 = try responder.writeMessage(payload: hex(m1.payload))
        #expect(msg2 == (try hex(m1.ciphertext)))
        #expect(try initiator.readMessage(msg2) == hex(m1.payload))

        #expect(initiator.isComplete && responder.isComplete)
        #expect(initiator.handshakeHash == responder.handshakeHash)
        if let h = v.handshake_hash {
            #expect(initiator.handshakeHash == (try hex(h)))
        }

        // 之后的消息轮流由发起方、应答方发出。
        var (iSend, iRecv) = try initiator.split()
        var (rRecv, rSend) = try responder.split()
        for (i, m) in v.messages.enumerated().dropFirst(2) {
            let payload = try hex(m.payload)
            if i % 2 == 0 {
                let ct = try iSend.encrypt(plaintext: payload)
                #expect(ct == (try hex(m.ciphertext)), "消息 \(i)")
                #expect(try rRecv.decrypt(ciphertext: ct) == payload)
            } else {
                let ct = try rSend.encrypt(plaintext: payload)
                #expect(ct == (try hex(m.ciphertext)), "消息 \(i)")
                #expect(try iRecv.decrypt(ciphertext: ct) == payload)
            }
        }
    }
}

// MARK: - Simlink 跨语言向量

struct SimlinkVectors: Decodable {
    struct KeyPair: Decodable {
        var `private`: String
        var `public`: String
    }

    struct Transport: Decodable {
        var direction: String
        var counter: Int
        var ad: String
        var plaintext: String
        var ciphertext: String
    }

    struct Handshake: Decodable {
        var channel: String
        var prologue: String
        var msg1_payload: String
        var msg1: String
        var msg2_payload: String
        var msg2: String
        var handshake_hash: String
        var c2h_key: String
        var h2c_key: String
        var transport: [Transport]
    }

    struct ExplicitNonce: Decodable {
        var channel: String
        var direction: String
        var nonce: String
        var ad: String
        var plaintext: String
        var ciphertext: String
    }

    struct Exchange: Decodable {
        var sid: String
        var n: String
        var request_header_json: String
        var request_body: String
        var request_envelope: String
        var request_frame: String
        var request_ad: String
        var request: String
        var response_header_json: String
        var response_body: String
        var response_envelope: String
        var response_frame: String
        var response_ad: String
        var response: String
    }

    struct X: Decodable {
        var handshake_request: String
        var handshake_response: String
        var session_info_json: String
        var session_unknown: String
        var exchanges: [Exchange]
    }

    struct Padding: Decodable {
        var content_repeat: String
        var content_length: Int
        var padded_length: Int
        var padded_sha256: String
        var padded: String?
    }

    struct Chunk: Decodable {
        var payload: String
        var chunk: String
    }

    struct Event: Decodable {
        var content: String
        var frame: String
        var ciphertext: String
        var chunk: String
    }

    struct E: Decodable {
        var events: [Event]
        var stream: String
    }

    struct Call: Decodable {
        var direction: String
        var counter: Int
        var type: String
        var json: String?
        var seq: UInt32?
        var audio: String?
        var plaintext: String
        var ciphertext: String
    }

    var version: Int
    var protocol_name: String
    var keys: [String: KeyPair]
    var handshakes: [Handshake]
    var explicit_nonce: [ExplicitNonce]
    var x: X
    var padding: [Padding]
    var chunks: [Chunk]
    var e: E
    var c: [Call]
}

/// 解析 16 个 hex 字符的 8 字节大端数。
func uint64(hex s: String) throws -> UInt64 {
    let d = try hex(s)
    try #require(d.count == 8)
    return d.reduce(0) { $0 << 8 | UInt64($1) }
}

@Suite("Noise 跨语言向量")
struct SimlinkNoiseVectorTests {
    let v: SimlinkVectors

    init() throws {
        v = try VectorFile.load("noise-vectors", as: SimlinkVectors.self)
    }

    func key(_ name: String) throws -> Curve25519.KeyAgreement.PrivateKey {
        let pair = try #require(v.keys[name])
        let k = try privateKey(pair.private)
        #expect(k.publicKey.rawRepresentation == (try hex(pair.public)), "\(name) 公钥")
        return k
    }

    var sealedKeys: SealedKeys {
        get throws {
            try SealedKeys(
                homePublicKey: hex(#require(v.keys["home_static"]).public),
                devicePrivateKey: hex(#require(v.keys["phone_static"]).private)
            )
        }
    }

    /// 用向量里的固定临时密钥跑一遍某个通道的握手，返回两端的传输状态。
    func handshake(_ hv: SimlinkVectors.Handshake) throws
        -> (phone: (c2h: NoiseCipherState, h2c: NoiseCipherState), home: (c2h: NoiseCipherState, h2c: NoiseCipherState))
    {
        let channel = try #require(SealedChannel(rawValue: hv.channel))
        #expect(try hex(hv.prologue) == Noise.prologue(channel: hv.channel))
        #expect(hv.msg1_payload.isEmpty)

        // 手机一侧走公开的 NoiseChannelHandshake（只是注入了临时密钥）。
        let phone = try NoiseChannelHandshake(keys: sealedKeys, channel: channel, ephemeral: key("phone_ephemeral"))
        #expect(phone.message1 == (try hex(hv.msg1)), "\(hv.channel) msg1")

        var home = try NoiseHandshake(
            role: .responder, prologue: hex(hv.prologue), staticKey: key("home_static"),
            ephemeral: key("home_ephemeral")
        )
        #expect(try home.readMessage(phone.message1).isEmpty)
        #expect(home.remoteStatic == (try key("phone_static")).publicKey.rawRepresentation)
        let msg2 = try home.writeMessage(payload: hex(hv.msg2_payload))
        #expect(msg2 == (try hex(hv.msg2)), "\(hv.channel) msg2")

        let r = try phone.finishRaw(message2: msg2)
        #expect(r.payload == (try hex(hv.msg2_payload)))
        #expect(r.handshakeHash == (try hex(hv.handshake_hash)))
        #expect(home.handshakeHash == (try hex(hv.handshake_hash)))
        #expect(r.c2h.keyData == (try hex(hv.c2h_key)))
        #expect(r.h2c.keyData == (try hex(hv.h2c_key)))
        let (hc2h, hh2c) = try home.split()
        #expect(hc2h.keyData == r.c2h.keyData && hh2c.keyData == r.h2c.keyData)
        return ((r.c2h, r.h2c), (hc2h, hh2c))
    }

    @Test func header() {
        #expect(v.version == 1)
        #expect(v.protocol_name == Noise.protocolName)
        #expect(v.handshakes.map(\.channel) == ["x", "e", "c"])
    }

    @Test func handshakesAndImplicitTransport() throws {
        for hv in v.handshakes {
            var (phone, home) = try handshake(hv)
            for t in hv.transport {
                let ad = try hex(t.ad), pt = try hex(t.plaintext), ct = try hex(t.ciphertext)
                if t.direction == "c2h" {
                    #expect(phone.c2h.counter == UInt64(t.counter))
                    #expect(try phone.c2h.encrypt(ad: ad, plaintext: pt) == ct, "\(hv.channel) c2h \(t.counter)")
                    #expect(try home.c2h.decrypt(ad: ad, ciphertext: ct) == pt)
                } else {
                    #expect(home.h2c.counter == UInt64(t.counter))
                    #expect(try home.h2c.encrypt(ad: ad, plaintext: pt) == ct, "\(hv.channel) h2c \(t.counter)")
                    #expect(try phone.h2c.decrypt(ad: ad, ciphertext: ct) == pt)
                }
            }
        }
    }

    @Test func handshakeMessagesFailWhenTampered() throws {
        let hv = try #require(v.handshakes.first)
        let msg1 = try hex(hv.msg1)
        for i in [0, 40, msg1.count - 1] {
            var bad = msg1
            bad[i] ^= 0x01
            var home = try NoiseHandshake(role: .responder, prologue: hex(hv.prologue), staticKey: key("home_static"))
            #expect(throws: SealError.self) { try home.readMessage(bad) }
            // 失败之后状态作废，正确的消息也不能再用它读。
            #expect(throws: SealError.self) { try home.readMessage(msg1) }
        }
        // 挪到别的通道（prologue 不同）也会失败。
        var other = try NoiseHandshake(role: .responder, prologue: Noise.prologue(channel: "e"), staticKey: key("home_static"))
        #expect(throws: SealError.self) { try other.readMessage(msg1) }

        let phone = try NoiseChannelHandshake(keys: sealedKeys, channel: .requests, ephemeral: key("phone_ephemeral"))
        var msg2 = try hex(hv.msg2)
        msg2[msg2.count - 1] ^= 0x80
        #expect(throws: SealError.self) { try phone.finish(message2: msg2) }
        #expect(throws: SealError.self) { try phone.finish(message2: Data(repeating: 0, count: 10)) }
        // 低阶点（全零公钥）做临时密钥：DH 结果全零，拒绝。
        var lowOrder = try hex(hv.msg2)
        lowOrder.replaceSubrange(0..<32, with: Data(repeating: 0, count: 32))
        #expect(throws: SealError.self) { try phone.finish(message2: lowOrder) }
    }

    @Test func explicitNonces() throws {
        let hx = try #require(v.handshakes.first { $0.channel == "x" })
        let (phone, home) = try handshake(hx)
        for x in v.explicit_nonce {
            #expect(x.channel == "x")
            let n = try uint64(hex: x.nonce)
            let ad = try hex(x.ad), pt = try hex(x.plaintext), ct = try hex(x.ciphertext)
            let (sender, receiver) = x.direction == "c2h" ? (phone.c2h, home.c2h) : (home.h2c, phone.h2c)
            #expect(try sender.encrypt(nonce: n, ad: ad, plaintext: pt) == ct, "\(x.direction) n=\(x.nonce)")
            #expect(try receiver.decrypt(nonce: n, ad: ad, ciphertext: ct) == pt)
            // 换 nonce、换方向的密钥都解不开。
            let otherNonce = n == .max - 1 ? n - 1 : n + 1 // 2^64-1 是保留值，会先报 nonceExhausted
            #expect(throws: SealError.decryptFailed) { try receiver.decrypt(nonce: otherNonce, ad: ad, ciphertext: ct) }
            #expect(throws: SealError.decryptFailed) { try sender.decrypt(nonce: n, ad: ad + Data([0]), ciphertext: ct) }
        }
        #expect(throws: SealError.nonceExhausted) { try phone.c2h.encrypt(nonce: .max, ad: Data(), plaintext: Data()) }
    }

    @Test func xChannel() throws {
        let hx = try #require(v.handshakes.first { $0.channel == "x" })
        let (phone, home) = try handshake(hx)
        #expect(XChannel.handshakeBody(message1: try hex(hx.msg1)) == (try hex(v.x.handshake_request)))
        #expect(try hex(v.x.handshake_response) == (try hex(hx.msg2)))
        let info = try XChannel.SessionInfo(json: hex(v.x.session_info_json))
        #expect(info.sid.hexString == "5a1d0c0ffee15eed" && info.ttl == 43200)
        #expect(info.json() == (try hex(v.x.session_info_json)))
        #expect(XChannel.isSessionUnknown(try hex(v.x.session_unknown)))

        guard case .handshake(let m1) = try XChannel.parseRequest(hex(v.x.handshake_request)) else {
            Issue.record("握手请求应解析为 handshake")
            return
        }
        #expect(m1 == (try hex(hx.msg1)))

        for ex in v.x.exchanges {
            let sid = try hex(ex.sid), n = try uint64(hex: ex.n)
            #expect(sid.count == 8)

            // 请求：信封 → 填充 → AEAD → 请求体，每一步都逐字节比对。
            let envelope = try SealedEnvelope.encode(headerJSON: hex(ex.request_header_json), body: hex(ex.request_body))
            #expect(envelope == (try hex(ex.request_envelope)))
            #expect(try SealedFrame.pad(envelope) == hex(ex.request_frame))
            #expect(XChannel.requestAD(sid: sid) == (try hex(ex.request_ad)))
            let request = try XChannel.sealRequest(c2h: phone.c2h, sid: sid, n: n, content: envelope)
            #expect(request == (try hex(ex.request)), "请求 n=\(ex.n)")

            // home 一侧解开请求，头部语义一致。
            guard case .sealed(let rsid, let rn, let ct) = try XChannel.parseRequest(request) else {
                Issue.record("应解析为密封请求")
                continue
            }
            #expect(rsid == sid && rn == n)
            let frame = try home.c2h.decrypt(nonce: rn, ad: XChannel.requestAD(sid: rsid), ciphertext: ct)
            let (reqHeader, reqBody) = try SealedEnvelope.decodeRequest(SealedFrame.unpad(frame))
            let expectedHeader = try JSONDecoder().decode(SealedEnvelope.RequestHeader.self, from: hex(ex.request_header_json))
            #expect(reqHeader == expectedHeader)
            #expect(reqBody == (try hex(ex.request_body)))

            // 响应：home 封装的字节和向量一致，手机按同一个 n 解开。
            let respEnvelope = try SealedEnvelope.encode(headerJSON: hex(ex.response_header_json), body: hex(ex.response_body))
            #expect(respEnvelope == (try hex(ex.response_envelope)))
            #expect(try SealedFrame.pad(respEnvelope) == hex(ex.response_frame))
            #expect(XChannel.responseAD(sid: sid) == (try hex(ex.response_ad)))
            #expect(try XChannel.sealResponse(h2c: home.h2c, sid: sid, n: n, content: respEnvelope) == hex(ex.response))

            let opened = try XChannel.openResponse(h2c: phone.h2c, sid: sid, n: n, body: hex(ex.response))
            #expect(opened == respEnvelope)
            let (respHeader, respBody) = try SealedEnvelope.decodeResponse(opened)
            let expectedResp = try JSONDecoder().decode(SealedEnvelope.ResponseHeader.self, from: hex(ex.response_header_json))
            #expect(respHeader == expectedResp)
            #expect(respBody == (try hex(ex.response_body)))

            // 反例：换 n、换 AD（把请求当响应）、换密钥都解不开。
            #expect(throws: XResponseError.self) {
                try XChannel.openResponse(h2c: phone.h2c, sid: sid, n: n &+ 1, body: hex(ex.response))
            }
            #expect(throws: SealError.decryptFailed) {
                try phone.h2c.decrypt(nonce: n, ad: XChannel.requestAD(sid: sid), ciphertext: hex(ex.response))
            }
            #expect(throws: SealError.decryptFailed) {
                try phone.c2h.decrypt(nonce: n, ad: XChannel.responseAD(sid: sid), ciphertext: hex(ex.response))
            }
        }
        #expect(throws: XResponseError.sessionUnknown) {
            try XChannel.openResponse(h2c: phone.h2c, sid: Data(count: 8), n: 0, body: hex(v.x.session_unknown))
        }
    }

    @Test func padding() throws {
        for p in v.padding {
            let byte = try hex(p.content_repeat)
            let content = Data(repeating: try #require(byte.first), count: p.content_length)
            #expect(try SealedFrame.paddedLength(contentLength: p.content_length) == p.padded_length)
            let padded = try SealedFrame.pad(content)
            #expect(padded.count == p.padded_length)
            #expect(Data(SHA256.hash(data: padded)) == (try hex(p.padded_sha256)), "长度 \(p.content_length)")
            if let expected = p.padded {
                #expect(padded == (try hex(expected)))
            }
            #expect(try SealedFrame.unpad(padded) == content)
        }
    }

    @Test func chunks() throws {
        var decoder = ChunkDecoder(maxChunkLength: 1 << 20)
        var all = Data()
        for c in v.chunks {
            #expect(ChunkDecoder.encode(try hex(c.payload)) == (try hex(c.chunk)))
            all.append(try hex(c.chunk))
        }
        // 逐字节喂进去，切在任何位置都能还原。
        var out: [Data] = []
        for b in all {
            if let chunk = try decoder.append(b) { out.append(chunk) }
        }
        #expect(out == (try v.chunks.map { try hex($0.payload) }))
        #expect(!decoder.hasPartialChunk)
    }

    @Test func eventStream() throws {
        let he = try #require(v.handshakes.first { $0.channel == "e" })
        var (phone, home) = try handshake(he)
        var expectedStream = ChunkDecoder.encode(try hex(he.msg2))
        for (i, ev) in v.e.events.enumerated() {
            let content = try hex(ev.content)
            let frame = try SealedFrame.pad(content)
            #expect(frame == (try hex(ev.frame)))
            let ct = try home.h2c.encrypt(plaintext: frame)
            #expect(ct == (try hex(ev.ciphertext)), "事件 \(i)")
            #expect(ChunkDecoder.encode(ct) == (try hex(ev.chunk)))
            expectedStream.append(ChunkDecoder.encode(ct))
        }
        #expect(expectedStream == (try hex(v.e.stream)))

        // 手机一侧：只凭整条流的字节，用公开的握手 API 走一遍接收路径。
        var decoder = ChunkDecoder(maxChunkLength: 1 << 20)
        let chunks = try decoder.append(hex(v.e.stream))
        let phoneHandshake = try NoiseChannelHandshake(keys: sealedKeys, channel: .events, ephemeral: key("phone_ephemeral"))
        let session = try phoneHandshake.finish(message2: chunks[0])
        var contents: [String] = []
        for chunk in chunks.dropFirst() {
            contents.append(String(decoding: try SealedFrame.unpad(session.open(chunk)), as: UTF8.self))
        }
        #expect(contents.contains(": keepalive"))
        #expect(contents == v.e.events.map { String(decoding: (try? hex($0.content)) ?? Data(), as: UTF8.self) })
        _ = phone
    }

    @Test func callChannel() throws {
        let hc = try #require(v.handshakes.first { $0.channel == "c" })
        var (phone, home) = try handshake(hc)
        // 手机一侧同时用公开的会话 API，验证它和底层状态结果一致。
        let session = try NoiseChannelHandshake(keys: sealedKeys, channel: .call, ephemeral: key("phone_ephemeral"))
            .finish(message2: hex(hc.msg2))

        for (i, m) in v.c.enumerated() {
            let message: CallChannelMessage
            if m.type == "control" {
                message = .control(try hex(#require(m.json)))
            } else {
                message = .audio(seq: try #require(m.seq), payload: try hex(#require(m.audio)))
            }
            let plaintext = try message.encoded()
            #expect(plaintext == (try hex(m.plaintext)), "第 \(i) 条明文")
            #expect(try CallChannelMessage(decoding: plaintext) == message)
            if m.type == "control" { #expect(plaintext.count == 257) }

            let ct = try hex(m.ciphertext)
            if m.direction == "c2h" {
                #expect(phone.c2h.counter == UInt64(m.counter))
                #expect(try phone.c2h.encrypt(plaintext: plaintext) == ct, "第 \(i) 条 c2h")
                #expect(try session.seal(message) == ct)
                #expect(try home.c2h.decrypt(ciphertext: ct) == plaintext)
            } else {
                #expect(home.h2c.counter == UInt64(m.counter))
                #expect(try home.h2c.encrypt(plaintext: plaintext) == ct, "第 \(i) 条 h2c")
                #expect(try session.openCallMessage(ct) == message)
            }
        }
    }
}
