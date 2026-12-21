import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import SimlinkCore

/// 断言错误是传输层错误（可重试），而且绝不是 `.unauthorized`。
func expectTransportError(_ error: any Error, sourceLocation: SourceLocation = #_sourceLocation) {
    guard let g = error as? GatewayError, case .transport = g else {
        Issue.record("应是 GatewayError.transport，实际是 \(error)", sourceLocation: sourceLocation)
        return
    }
    #expect(g.isRetryable, sourceLocation: sourceLocation)
}

@Suite("密封模式：配对")
struct SealedPairingTests {
    @Test func pairsOverSealedSessionAndReturnsKeys() async throws {
        let home = FakeHome()
        let creds = try await Pairing.pair(link: home.link(), deviceName: "测试手机", session: HTTPStub.session)

        #expect(creds.deviceID == "d_3c04d30a143a")
        #expect(creds.token == "2jWo0-0IoDmRBzrR58vsnxP59nA4mWmu9LMGlA-uCWg")
        #expect(creds.baseURL == home.baseURL)
        #expect(creds.homePublicKey == home.homePublicKey)
        let keys = try #require(try creds.sealedKeys())
        #expect(creds.isSealed)
        // home 登记的正是本设备的静态公钥。
        #expect(home.registeredDevices == [keys.devicePublicKey])

        // 内层：第一个密封请求就是 POST /v1/pair，没有 token。
        let inner = try #require(home.innerRequests.first)
        #expect(home.innerRequests.count == 1)
        #expect(inner.method == "POST" && inner.path == "/v1/pair")
        #expect(inner.headers["authorization"] == nil)
        #expect(inner.headers["content-type"] == "application/json; charset=utf-8")
        let body = try #require(try JSONSerialization.jsonObject(with: inner.body) as? [String: Any])
        #expect(body["code"] as? String == FakeHome.pairCode)
        #expect(body["device_name"] as? String == "测试手机")

        // 外层：只有 {root}/x 的两个 POST（握手 + 请求），edge 看不到配对码、设备名和 token 头。
        let outer = home.outerRequests
        #expect(outer.map { $0.url?.path() } == [FakeHome.secretPath + "/x", FakeHome.secretPath + "/x"])
        #expect(outer.map { $0.httpBody?.first } == [0x01, 0x02])
        for r in outer {
            #expect(r.httpMethod == "POST")
            #expect(r.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(r.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
            let raw = try #require(r.httpBody)
            #expect(raw.range(of: Data(FakeHome.pairCode.utf8)) == nil)
            #expect(raw.range(of: Data("测试手机".utf8)) == nil)
        }
        // 握手消息 1 的载荷为空：0x01 ‖ e(32) ‖ s(32+16) ‖ tag(16)。
        #expect(outer[0].httpBody?.count == 1 + 96)
    }

    @Test func requestsAfterPairingUseAFreshSession() async throws {
        let home = FakeHome()
        let creds = try await Pairing.pair(link: home.link(), deviceName: "x", session: HTTPStub.session)
        #expect(home.xHandshakes == 1)
        // 配对那条会话只能调 /v1/pair，之后的请求必须重新握手（否则会被当成 401）。
        let status = try await home.client(creds).status()
        #expect(status.version == "mock-0.1")
        #expect(home.xHandshakes == 2)
        #expect(home.innerRequests.last?.headers["authorization"] == "Bearer " + creds.token)
    }

    @Test func badCodeIsAServerError() async throws {
        let home = FakeHome()
        await #expect(throws: GatewayError.server(status: 400, code: "bad_code", message: "bad code")) {
            try await Pairing.pair(link: home.link(code: "wrong"), deviceName: "x", session: HTTPStub.session)
        }
        #expect(home.registeredDevices.isEmpty)
    }

    @Test func relayOfflineDuringPairingIsATransportError() async throws {
        let home = FakeHome()
        home.setOuter { _ in StubResponse(status: 503, headers: ["X-Relay": "offline"], chunks: []) }
        do {
            _ = try await Pairing.pair(link: home.link(), deviceName: "x", session: HTTPStub.session)
            Issue.record("应该失败")
        } catch {
            expectTransportError(error)
        }
    }

    @Test func wrongHomeKeyFailsTheHandshake() async throws {
        let home = FakeHome()
        home.setImpostor(true)
        do {
            _ = try await Pairing.pair(link: home.link(), deviceName: "x", session: HTTPStub.session)
            Issue.record("应该失败")
        } catch {
            expectTransportError(error)
        }
        #expect(home.innerRequests.isEmpty)
    }
}

@Suite("密封模式：请求")
struct SealedRequestTests {
    @Test func roundTripCarriesTheSameRequestAsPlaintextMode() async throws {
        let home = FakeHome { r in
            r.path == "/v1/messages" ? .json(201, Fixtures.sentMessage) : .json(404, "{}")
        }
        let creds = home.makeCredentials()
        let msg = try await home.client(creds).sendMessage(to: "10086", body: "CXYE", clientID: "c-1")
        #expect(msg.id == "m_ba21ee3378906677")

        let inner = try #require(home.innerRequests.last)
        #expect(inner.method == "POST")
        #expect(inner.path == "/v1/messages")
        #expect(inner.headers["authorization"] == "Bearer tok-sealed")
        #expect(inner.headers["accept"] == "application/json")
        let body = try #require(try JSONSerialization.jsonObject(with: inner.body) as? [String: Any])
        #expect(body["to"] as? String == "10086")
        #expect(body["body"] as? String == "CXYE")
        #expect(inner.n == 0)

        // 外层：没有 /v1 路径、没有 token、密文里也找不到正文。
        for r in home.outerRequests {
            #expect(r.url?.path() == FakeHome.secretPath + "/x")
            #expect(r.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(r.httpBody?.range(of: Data("CXYE".utf8)) == nil)
        }
    }

    @Test func pathAndQueryMatchPlaintextEncoding() async throws {
        let home = FakeHome { _ in .empty() }
        let client = home.client(home.makeCredentials())
        try await client.deleteThread(peer: "+8613800138000", upToTimestamp: 42)
        _ = try? await client.sync(since: "0", limit: 50)
        let inner = home.innerRequests
        #expect(inner.map(\.method) == ["DELETE", "GET"])
        #expect(inner[0].path == "/v1/threads?peer=%2B8613800138000&up_to_ts=42")
        #expect(inner[0].headers["content-type"] == nil)
        #expect(inner[1].path == "/v1/sync?since=0&limit=50")
        // 同一会话里 nonce 依次递增。
        #expect(inner.map(\.n) == [0, 1])
        #expect(Set(inner.map(\.sid)).count == 1)
    }

    @Test func concurrentRequestsShareOneHandshake() async throws {
        let home = FakeHome()
        home.setHandshakeDelay(0.3)
        let client = home.client(home.makeCredentials())
        let count = 16
        let versions = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<count {
                group.addTask { try await client.status().version }
            }
            var out: [String] = []
            for try await v in group { out.append(v) }
            return out
        }
        #expect(versions == Array(repeating: "mock-0.1", count: count))
        #expect(home.xHandshakes == 1)
        let nonces = home.innerRequests.map(\.n)
        #expect(Set(nonces) == Set((0..<UInt64(count))))
    }

    @Test func clientsWithTheSameCredentialsShareTheSession() async throws {
        let home = FakeHome()
        let creds = home.makeCredentials()
        _ = try await home.client(creds).status()
        // 另建一个客户端（token 变了也不影响会话）。
        var other = creds
        other.token = "tok-other"
        _ = try await home.client(other).status()
        #expect(home.xHandshakes == 1)
        #expect(home.innerRequests.map(\.n) == [0, 1])
    }

    @Test func sessionUnknownTriggersOneRehandshakeAndRetry() async throws {
        let home = FakeHome()
        let client = home.client(home.makeCredentials())
        _ = try await client.status()
        let firstSID = try #require(home.innerRequests.last?.sid)

        home.forgetSessions() // home 重启
        let status = try await client.status()
        #expect(status.version == "mock-0.1")
        #expect(home.xHandshakes == 2)
        #expect(home.sealedRequests == 3) // 1 次成功 + 1 次被回 0x00 + 1 次重发
        let retried = try #require(home.innerRequests.last)
        #expect(retried.sid != firstSID)
        #expect(retried.n == 0)
        #expect(home.innerRequests.count == 2)
    }

    @Test func expiringSessionIsRenewedBeforeTheHomeDropsIt() async throws {
        let home = FakeHome()
        home.setTTL(1)
        let client = home.client(home.makeCredentials())
        // ttl 很短也能用刚握手的会话，不会反复握手。
        _ = try await client.status()
        #expect(home.xHandshakes == 1)
        try await Task.sleep(for: .milliseconds(1100))
        // 到期后本地主动换新会话，而不是等 home 回"会话未知"。
        _ = try await client.status()
        #expect(home.xHandshakes == 2)
        #expect(home.sealedRequests == 2)
    }

    @Test func sessionUnknownTwiceIsATransportError() async throws {
        let home = FakeHome()
        home.setAlwaysSessionUnknown(true)
        do {
            _ = try await home.client(home.makeCredentials()).status()
            Issue.record("应该失败")
        } catch {
            expectTransportError(error)
        }
        // 只重试一次：两次握手、两次请求。
        #expect(home.xHandshakes == 2)
        #expect(home.sealedRequests == 2)
    }

    @Test(arguments: [404, 413, 429, 503, 504, 401, 500])
    func outerErrorsAreTransportErrorsNeverUnauthorized(status: Int) async throws {
        let home = FakeHome()
        let creds = home.makeCredentials()
        let headers = status == 503 ? ["X-Relay": "offline"] : [:]
        // edge 自己的错误页：带一个像模像样的 JSON 错误体也不能被当成业务错误。
        let page = Data(#"{"error": {"code": "unauthorized", "message": "x"}}"#.utf8)
        home.setOuter { _ in StubResponse(status: status, headers: headers, chunks: [page]) }
        do {
            _ = try await home.client(creds).status()
            Issue.record("应该失败")
        } catch {
            expectTransportError(error)
        }
    }

    /// 网关收下请求却不应答就关了这条流（请求坏了、认证不过，或请求途中网关的连接断了）：
    /// 真实的 edge 回 503、空响应体、**不带** `X-Relay`（网关还有别的连接连着 edge 时）。和 `X-Relay: offline` 一样
    /// 是可重试的传输层错误，不能当成 401，也不丢掉会话。
    @Test func homeClosedWithoutAnswerIsRetryableTransportError() async throws {
        let home = FakeHome()
        let client = home.client(home.makeCredentials())
        _ = try await client.status()
        home.setOuter { _ in StubResponse(status: 503, headers: ["Content-Length": "0"], chunks: []) }
        do {
            _ = try await client.status()
            Issue.record("应该失败")
        } catch let error as GatewayError {
            expectTransportError(error)
            #expect(error.isRetryable)
        }
        home.setOuter(nil)
        _ = try await client.status()
        #expect(home.xHandshakes == 1, "会话不受影响，不用重新握手")
    }

    @Test func outerErrorOnARequestAfterHandshake() async throws {
        let home = FakeHome()
        let client = home.client(home.makeCredentials())
        _ = try await client.status()
        home.setOuter { _ in StubResponse(status: 503, headers: ["X-Relay": "offline"], chunks: []) }
        do {
            _ = try await client.status()
            Issue.record("应该失败")
        } catch {
            expectTransportError(error)
        }
        // 恢复后照常（会话还在，不用重新握手）。
        home.setOuter(nil)
        _ = try await client.status()
        #expect(home.xHandshakes == 1)
    }

    @Test func undecryptableResponseIsATransportError() async throws {
        let home = FakeHome()
        home.setGarbleResponses(true)
        do {
            _ = try await home.client(home.makeCredentials()).status()
            Issue.record("应该失败")
        } catch {
            expectTransportError(error)
        }
    }

    @Test func networkFailureIsATransportError() async throws {
        let home = FakeHome()
        let creds = home.makeCredentials()
        var broken = creds
        broken.baseURL = URL(string: "https://nowhere-\(UUID().uuidString.prefix(6)).test/a/phone-secret")!
        do {
            _ = try await home.client(broken).status()
            Issue.record("应该失败")
        } catch {
            expectTransportError(error)
        }
    }

    @Test func innerStatusesMapExactlyLikePlaintextMode() async throws {
        let cases: [(FakeHome.Reply, GatewayError)] = [
            (.json(401, #"{"error": {"code": "unauthorized", "message": "x"}}"#), .unauthorized),
            (.json(410, #"{"error": {"code": "cursor_expired", "message": "x"}}"#), .cursorExpired),
            (.json(503, #"{"error": {"code": "modem_offline", "message": "x"}}"#), .modemOffline),
            (.json(409, #"{"error": {"code": "busy", "message": "x"}}"#), .busy),
            (.json(500, #"{"error": {"code": "internal", "message": "boom"}}"#),
             .server(status: 500, code: "internal", message: "boom")),
        ]
        for (reply, expected) in cases {
            let home = FakeHome { _ in reply }
            await #expect(throws: expected) {
                _ = try await home.client(home.makeCredentials()).status()
            }
        }
    }

    @Test func revokedDeviceGetsInnerUnauthorized() async throws {
        let home = FakeHome()
        // 设备公钥不在名单里（被撤销）：握手照样成功，但内层 401。
        let device = SealedKeys.generateDevicePrivateKey()
        let creds = Credentials(
            baseURL: home.baseURL, deviceID: "d", token: "t", pushKey: "k",
            homePublicKey: home.homePublicKey, devicePrivateKey: device
        )
        await #expect(throws: GatewayError.unauthorized) {
            _ = try await home.client(creds).status()
        }
    }

    @Test func halfConfiguredCredentialsAreUnauthorizedWithoutNetwork() async throws {
        let home = FakeHome()
        let creds = Credentials(
            baseURL: home.baseURL, deviceID: "d", token: "t", pushKey: "k", homePublicKey: home.homePublicKey
        )
        #expect(creds.isSealed)
        await #expect(throws: GatewayError.unauthorized) {
            _ = try await home.client(creds).status()
        }
        #expect(home.outerRequests.isEmpty)
    }
}

@Suite("密封模式：事件流")
struct SealedEventStreamTests {
    static let events = [
        #"event: sync"# + "\n" + #"data: {"seq": 7}"#,
        ": keepalive",
        #"event: status"# + "\n" + #"data: {"modem": {"online": true, "operator": "EXAMPLE", "rat": "LTE", "signal_bars": 3, "ims_registered": true, "in_call": false}}"#,
    ]

    /// 读完整条流，返回交出的字节和过程中的错误。
    static func drain(_ stream: AsyncThrowingStream<Data, any Error>) async -> (Data, (any Error)?) {
        var all = Data()
        do {
            for try await chunk in stream { all.append(chunk) }
            return (all, nil)
        } catch {
            return (all, error)
        }
    }

    @Test func yieldsPlaintextSSEBytesIncludingKeepalive() async throws {
        let home = FakeHome()
        home.setEvents(Self.events)
        let creds = home.makeCredentials()
        // 通过普通的 URLSessionEventStreamTransport：密封模式自动切换。
        let transport = URLSessionEventStreamTransport(credentials: creds, session: HTTPStub.session)
        let stream = try await transport.open()
        #expect(home.eHandshakes == 1)

        let (bytes, error) = await Self.drain(stream)
        #expect(error == nil)
        #expect(String(decoding: bytes, as: UTF8.self) == Self.events.map { $0 + "\n\n" }.joined())

        var parser = SSEParser()
        let parsed = parser.feed(bytes)
        #expect(parsed.map(\.event) == ["sync", "status"])
        #expect(parser.sawMessage)
        #expect(GatewayEventStream.map(parsed[0]) == .syncHint(seq: 7))

        let r = try #require(home.outerRequests.last)
        #expect(r.httpMethod == "POST")
        #expect(r.url?.path() == FakeHome.secretPath + "/e")
        #expect(r.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(r.httpBody?.count == 96) // 握手消息 1，载荷为空
    }

    @Test func keepaliveAloneRefreshesTheParser() async throws {
        let home = FakeHome()
        home.setEvents([": keepalive"])
        let stream = try await SealedEventStreamTransport(credentials: home.makeCredentials(), session: HTTPStub.session).open()
        let (bytes, error) = await Self.drain(stream)
        #expect(error == nil)
        var parser = SSEParser()
        #expect(parser.feed(bytes).isEmpty)
        #expect(parser.sawMessage)
    }

    @Test func corruptedChunkFailsTheStreamAfterEarlierEvents() async throws {
        let home = FakeHome()
        home.setEvents(Self.events, corrupt: 1)
        let stream = try await SealedEventStreamTransport(credentials: home.makeCredentials(), session: HTTPStub.session).open()
        let (bytes, error) = await Self.drain(stream)
        #expect(String(decoding: bytes, as: UTF8.self) == Self.events[0] + "\n\n")
        expectTransportError(try #require(error))
    }

    @Test func droppedChunkIsDetectedAsOutOfOrder() async throws {
        let home = FakeHome()
        home.setEvents(Self.events, drop: 0)
        let stream = try await SealedEventStreamTransport(credentials: home.makeCredentials(), session: HTTPStub.session).open()
        let (bytes, error) = await Self.drain(stream)
        #expect(bytes.isEmpty)
        expectTransportError(try #require(error))
    }

    @Test func badHandshakeReplyMeansNotConnected() async throws {
        let home = FakeHome()
        home.setImpostor(true)
        home.setEvents(Self.events)
        do {
            _ = try await SealedEventStreamTransport(credentials: home.makeCredentials(), session: HTTPStub.session).open()
            Issue.record("应该失败")
        } catch {
            expectTransportError(error)
        }
    }

    @Test func unregisteredDeviceStreamIsClosedBeforeHandshake() async throws {
        let home = FakeHome()
        let creds = Credentials(
            baseURL: home.baseURL, deviceID: "d", token: "t", pushKey: "k",
            homePublicKey: home.homePublicKey, devicePrivateKey: SealedKeys.generateDevicePrivateKey()
        )
        do {
            _ = try await SealedEventStreamTransport(credentials: creds, session: HTTPStub.session).open()
            Issue.record("应该失败")
        } catch {
            expectTransportError(error)
        }
    }

    @Test(arguments: [404, 429, 503, 401])
    func outerErrorsAreTransportErrors(status: Int) async throws {
        let home = FakeHome()
        home.setOuter { _ in StubResponse(status: status, headers: ["X-Relay": "offline"], chunks: []) }
        do {
            _ = try await SealedEventStreamTransport(credentials: home.makeCredentials(), session: HTTPStub.session).open()
            Issue.record("应该失败")
        } catch {
            expectTransportError(error)
        }
    }

    @Test func gatewayEventStreamWorksUnchangedOverSealedTransport() async throws {
        let home = FakeHome()
        home.setEvents(Self.events)
        let stream = GatewayEventStream(
            credentials: home.makeCredentials(), session: HTTPStub.session,
            configuration: .init(initialBackoff: .seconds(30), jitter: 0)
        )
        let events = stream.subscribe()
        stream.start()
        defer { stream.stop() }

        var seen: [GatewayEvent] = []
        for await e in events {
            seen.append(e)
            if case .modem = e { break }
        }
        #expect(seen.first == .connected)
        #expect(seen.contains(.syncHint(seq: 7)))
        guard case .modem(let m) = seen.last else {
            Issue.record("应收到 modem 事件")
            return
        }
        #expect(m.signalBars == 3)
    }
}

@Suite("通话通道会话")
struct NoiseChannelSessionTests {
    /// 用 SimlinkCore 的应答方在进程内完成一次 `c` 通道握手。
    static func connect() throws -> (NoiseChannelSession, home: (c2h: NoiseCipherState, h2c: NoiseCipherState)) {
        let homeKey = Curve25519.KeyAgreement.PrivateKey()
        let creds = Credentials(
            baseURL: URL(string: "https://relay.example.com/a/s")!, deviceID: "d", token: "t", pushKey: "k",
            homePublicKey: homeKey.publicKey.rawRepresentation, devicePrivateKey: SealedKeys.generateDevicePrivateKey()
        )
        let hs = try NoiseChannelHandshake(credentials: creds, channel: .call)
        var responder = try NoiseHandshake(role: .responder, prologue: Noise.prologue(channel: "c"), staticKey: homeKey)
        _ = try responder.readMessage(hs.message1)
        let msg2 = try responder.writeMessage()
        let session = try hs.finish(message2: msg2)
        let (c2h, h2c) = try responder.split()
        #expect(session.handshakeHash == responder.handshakeHash)
        return (session, (c2h, h2c))
    }

    @Test func messagesFlowBothWaysInOrder() throws {
        var (session, home) = try Self.connect()
        let attach = try CallChannelMessage.control(encoding: ["t": "attach", "call_id": "7d0e2f1a-3b4c-4d5e-8f60-718293a4b5c6"])
        let ct = try session.seal(attach)
        #expect(try CallChannelMessage(decoding: home.c2h.decrypt(ciphertext: ct)) == attach)

        let audio = CallChannelMessage.audio(seq: 1, payload: Data(repeating: 0xFF, count: 160))
        let down1 = try home.h2c.encrypt(plaintext: audio.encoded())
        let down2 = try home.h2c.encrypt(plaintext: CallChannelMessage.audio(seq: 2, payload: Data()).encoded())
        // 乱序：先来的第 2 条解不开，计数器不前进；之后第 1 条照常。
        #expect(throws: SealError.decryptFailed) { try session.openCallMessage(down2) }
        #expect(try session.openCallMessage(down1) == audio)
        #expect(try session.openCallMessage(down2) == .audio(seq: 2, payload: Data()))
    }

    @Test func plaintextCredentialsCannotStartAHandshake() {
        let creds = Credentials(baseURL: URL(string: "http://127.0.0.1:8080")!, deviceID: "d", token: "t", pushKey: "k")
        #expect(throws: SealError.invalidKey) { try NoiseChannelHandshake(credentials: creds, channel: .call) }
    }
}
