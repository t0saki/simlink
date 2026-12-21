import CryptoKit
import Foundation
import Testing
@testable import SimlinkCore

@Suite("配对链接的 k 参数")
struct PairingLinkKeyTests {
    static let homeKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
    static let relay = PairingLink.base64url("https://relay.example.com/a/phone-secret")

    @Test func parsesKeyAndRoundTrips() throws {
        let k = PairingLink.base64url(Self.homeKey)
        let link = try PairingLink(string: "simlink://pair?u=\(Self.relay)&c=abc&k=\(k)")
        #expect(link.homePublicKey == Self.homeKey)
        #expect(link.baseURL.absoluteString == "https://relay.example.com/a/phone-secret")
        #expect(link.isSealed)
        #expect(!link.isPlaintextToPublicHost)
        #expect(!link.isInsecure)
        #expect(try PairingLink(url: link.url) == link)
    }

    @Test func standardBase64KeyIsAccepted() throws {
        // 标准字母表、带填充也接受（和 u 一样宽松）；查询串里 `+` `/` `=` 要编码。
        let std = Self.homeKey.base64EncodedString().addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let link = try PairingLink(string: "simlink://pair?u=\(Self.relay)&c=abc&k=\(std)")
        #expect(link.homePublicKey == Self.homeKey)
    }

    @Test(arguments: [
        "",                                         // 出现了但是空的
        "!!!",                                      // 不是 base64
        PairingLink.base64url(Data(count: 31)),     // 31 字节
        PairingLink.base64url(Data(count: 33)),     // 33 字节
    ])
    func malformedKeyIsAnInvalidLink(k: String) {
        // 坏的 k 不能悄悄降级成明文模式。
        #expect(throws: PairingLink.ParseError.invalidBaseURL) {
            try PairingLink(string: "simlink://pair?u=\(Self.relay)&c=abc&k=\(k)")
        }
    }

    @Test(arguments: [
        ("https://gw.example.com", true, false),
        ("http://gw.example.com", true, true),
        ("http://192.168.1.20:8787", false, false),
        ("https://my-mac.local", false, false),
        ("http://127.0.0.1:18787", false, false),
    ])
    func plaintextWarnings(url: String, publicPlaintext: Bool, insecure: Bool) {
        let link = PairingLink(baseURL: URL(string: url)!, code: "c")
        #expect(!link.isSealed)
        #expect(link.isPlaintextToPublicHost == publicPlaintext)
        #expect(link.isInsecure == insecure)
        // 同样的地址带上 k 就是密封模式，都不警告。
        let sealed = PairingLink(baseURL: URL(string: url)!, code: "c", homePublicKey: Self.homeKey)
        #expect(!sealed.isPlaintextToPublicHost && !sealed.isInsecure)
    }
}

@Suite("密封模式的凭据")
struct SealedCredentialsTests {
    @Test func oldStoredCredentialsStillDecodeAsPlaintext() throws {
        // 旧版本 JSONEncoder 存下的样子（没有 Noise 密钥）。
        let old = #"{"baseURL":"http:\/\/127.0.0.1:18787","deviceID":"d_1","token":"t","pushKey":"a2V5"}"#
        let creds = try JSONDecoder().decode(Credentials.self, from: Data(old.utf8))
        #expect(creds == Credentials(baseURL: URL(string: "http://127.0.0.1:18787")!, deviceID: "d_1", token: "t", pushKey: "a2V5"))
        #expect(!creds.isSealed)
        #expect(try creds.sealedKeys() == nil)
        // 明文凭据编码后也不多出字段，旧版本 app 读得回去。
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(creds)) as? [String: Any])
        #expect(Set(json.keys) == ["baseURL", "deviceID", "token", "pushKey"])
    }

    @Test func sealedCredentialsRoundTripThroughTheStore() throws {
        let home = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let device = SealedKeys.generateDevicePrivateKey()
        let creds = Credentials(
            baseURL: URL(string: "https://relay.example.com/a/s")!, deviceID: "d", token: "t", pushKey: "k",
            homePublicKey: home, devicePrivateKey: device
        )
        let decoded = try JSONDecoder().decode(Credentials.self, from: JSONEncoder().encode(creds))
        #expect(decoded == creds)
        let keys = try #require(try decoded.sealedKeys())
        #expect(keys.homePublicKey == home && keys.devicePrivateKey == device)
        #expect(keys.devicePublicKey == (try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: device)).publicKey.rawRepresentation)

        let store = InMemoryCredentialStore()
        try store.save(creds)
        #expect(try store.load() == creds)
    }

    @Test func badKeysAreRejected() throws {
        let creds = Credentials(
            baseURL: URL(string: "https://relay.example.com/a/s")!, deviceID: "d", token: "t", pushKey: "k",
            homePublicKey: Data(count: 31), devicePrivateKey: Data(count: 32)
        )
        #expect(throws: SealError.invalidKey) { try creds.sealedKeys() }
        let onlyDevice = Credentials(
            baseURL: creds.baseURL, deviceID: "d", token: "t", pushKey: "k", devicePrivateKey: Data(count: 32)
        )
        #expect(onlyDevice.isSealed)
        #expect(throws: SealError.invalidKey) { try onlyDevice.sealedKeys() }
    }

    @Test func channelURLs() throws {
        let sealed = Credentials(
            baseURL: URL(string: "https://relay.example.com/a/phone-secret")!, deviceID: "d", token: "t", pushKey: "k",
            homePublicKey: Data(count: 32), devicePrivateKey: Data(count: 32)
        )
        #expect(sealed.url(for: .requests).absoluteString == "https://relay.example.com/a/phone-secret/x")
        #expect(sealed.url(for: .events).absoluteString == "https://relay.example.com/a/phone-secret/e")
        #expect(sealed.callChannelURL.absoluteString == "wss://relay.example.com/a/phone-secret/c")

        let plain = Credentials(baseURL: URL(string: "http://192.168.1.20:8787/gw")!, deviceID: "d", token: "t", pushKey: "k")
        #expect(plain.callChannelURL.absoluteString == "ws://192.168.1.20:8787/gw/v1/call")
    }

    @Test func relativeTargetMatchesPlaintextURL() throws {
        let base = URL(string: "https://gw.example.com/prefix")!
        let segments = ["v1", "threads"]
        let query = [("peer", "+8613800138000"), ("up_to_ts", "1")]
        let full = HTTPTransport.url(base: base, segments, query: query).absoluteString
        let target = HTTPTransport.relativeTarget(segments, query: query)
        #expect(full == "https://gw.example.com/prefix" + target)
        #expect(HTTPTransport.relativeTarget(["v1", "status"]) == "/v1/status")
    }
}

@Suite("密封层编解码的反例")
struct SealCodecNegativeTests {
    @Test func unpadRejectsBadFrames() throws {
        #expect(throws: SealError.truncated) { try SealedFrame.unpad(Data([0, 0, 0])) }
        #expect(throws: SealError.truncated) { try SealedFrame.unpad(Data([0, 0, 0, 5, 1, 2])) }
        var frame = (try? SealedFrame.pad(Data("hi".utf8))) ?? Data()
        frame[frame.count - 1] = 1
        #expect(throws: SealError.malformed("填充不是全 0")) { try SealedFrame.unpad(frame) }
        // 宽松：比档位大的全零填充也接受。
        #expect(try SealedFrame.unpad(Data([0, 0, 0, 1, 0x41]) + Data(count: 300)) == Data("A".utf8))
        #expect(throws: SealError.tooLarge) { try SealedFrame.paddedLength(contentLength: SealedFrame.maxContentLength + 1) }
        #expect(throws: SealError.tooLarge) { try SealedFrame.paddedLength(contentLength: -1) }
    }

    @Test func unpadWorksOnSlices() throws {
        let frame = try SealedFrame.pad(Data("slice".utf8))
        let shifted = (Data([9, 9, 9]) + frame).dropFirst(3)
        #expect(try SealedFrame.unpad(shifted) == Data("slice".utf8))
    }

    @Test func envelopeRejectsBadHeaders() throws {
        #expect(throws: SealError.truncated) { try SealedEnvelope.split(Data([0])) }
        #expect(throws: SealError.truncated) { try SealedEnvelope.split(Data([0, 10, 0x7B])) }
        #expect(throws: SealError.self) {
            try SealedEnvelope.decodeResponse(SealedEnvelope.encode(headerJSON: Data("null".utf8), body: Data()))
        }
        #expect(throws: SealError.self) {
            try SealedEnvelope.decodeResponse(SealedEnvelope.encode(headerJSON: Data(#"{"s":42}"#.utf8), body: Data()))
        }
        // 大小写不同的同名头部有歧义。
        let dup = #"{"m":"GET","p":"/v1/status","h":{"Accept":"a","accept":"b"}}"#
        #expect(throws: SealError.malformed("重复的头部")) {
            try SealedEnvelope.decodeRequest(SealedEnvelope.encode(headerJSON: Data(dup.utf8), body: Data()))
        }
        // 头部名统一转小写。
        let mixed = #"{"s":200,"h":{"Content-Type":"text/plain"}}"#
        let (h, body) = try SealedEnvelope.decodeResponse(SealedEnvelope.encode(headerJSON: Data(mixed.utf8), body: Data("x".utf8)))
        #expect(h.headers == ["content-type": "text/plain"])
        #expect(body == Data("x".utf8))
    }

    @Test func requestEnvelopeRoundTrip() throws {
        let header = SealedEnvelope.RequestHeader(method: "POST", path: "/v1/messages?a=1&b=<2>", headers: ["authorization": "Bearer x"])
        let (decoded, body) = try SealedEnvelope.decodeRequest(SealedEnvelope.encodeRequest(header, body: Data("{}".utf8)))
        #expect(decoded == header)
        #expect(body == Data("{}".utf8))
        #expect(throws: SealError.self) {
            try SealedEnvelope.encodeRequest(.init(method: "GET", path: "v1/status"), body: Data())
        }
    }

    @Test func chunkDecoderLimitsAndPartials() throws {
        var d = ChunkDecoder(maxChunkLength: 8)
        #expect(throws: SealError.tooLarge) { try d.append(Data([0, 0, 0, 9])) }

        var p = ChunkDecoder(maxChunkLength: 8)
        #expect(try p.append(Data([0, 0, 0, 3, 1])).isEmpty)
        #expect(p.hasPartialChunk)
        #expect(try p.append(Data([2, 3, 0, 0, 0, 0])) == [Data([1, 2, 3]), Data()])
        #expect(!p.hasPartialChunk)
    }

    @Test func xRequestParsing() throws {
        #expect(throws: SealError.truncated) { try XChannel.parseRequest(Data()) }
        #expect(throws: SealError.truncated) { try XChannel.parseRequest(Data([0x01])) }
        #expect(throws: SealError.truncated) { try XChannel.parseRequest(Data([0x02]) + Data(count: 20)) }
        #expect(throws: SealError.unknownType(0x07)) { try XChannel.parseRequest(Data([0x07, 1, 2])) }
        #expect(!XChannel.isSessionUnknown(Data([0x00, 0x00])))
        #expect(throws: SealError.self) { try XChannel.SessionInfo(json: Data(#"{"sid":"5a1d","ttl":10}"#.utf8)) }
        #expect(throws: SealError.self) { try XChannel.SessionInfo(json: Data(#"{"sid":"5a1d0c0ffee15eed","ttl":0}"#.utf8)) }
        #expect(throws: SealError.self) { try XChannel.SessionInfo(json: Data(#"{"ttl":10}"#.utf8)) }
    }

    @Test func callMessages() throws {
        #expect(throws: SealError.truncated) { try CallChannelMessage(decoding: Data()) }
        #expect(throws: SealError.truncated) { try CallChannelMessage(decoding: Data([0x02, 0, 0, 1])) }
        #expect(throws: SealError.unknownType(0x03)) { try CallChannelMessage(decoding: Data([0x03, 0])) }
        #expect(throws: SealError.self) { try CallChannelMessage.control(Data("[1]".utf8)).encoded() }
        #expect(throws: SealError.self) { try CallChannelMessage.control(Data("{oops".utf8)).encoded() }
        // 控制消息内容不是 JSON 对象：解码拒绝。
        var notObject = Data([0x01])
        try SealedFrame.append(Data("\"x\"".utf8), to: &notObject)
        #expect(throws: SealError.malformed("控制消息不是 JSON 对象")) { try CallChannelMessage(decoding: notObject) }

        struct Ping: Encodable { var t = "ping"; var n = 17 }
        let ping = try CallChannelMessage.control(encoding: Ping())
        #expect(ping == .control(Data(#"{"n":17,"t":"ping"}"#.utf8)))
        let encoded = try ping.encoded()
        #expect(encoded.count == 257)
        #expect(try CallChannelMessage(decoding: encoded) == ping)

        let audio = CallChannelMessage.audio(seq: 0xFFFF_FFFE, payload: Data(repeating: 0x7F, count: 160))
        let a = try audio.encoded()
        #expect(a.count == 165)
        #expect(a.prefix(5) == Data([0x02, 0xFF, 0xFF, 0xFF, 0xFE]))
        #expect(try CallChannelMessage(decoding: a) == audio)
        #expect(try CallChannelMessage(decoding: a.dropFirst(0)) == audio)
    }

    @Test func hex() throws {
        #expect(Data([0x00, 0xAB, 0xFF]).hexString == "00abff")
        #expect(Data(hex: "00ABff") == Data([0x00, 0xAB, 0xFF]))
        #expect(Data(hex: "abc") == nil)
        #expect(Data(hex: "zz") == nil)
    }
}
