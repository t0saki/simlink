import Foundation
import Testing
@testable import SimlinkCore

@Suite("HTTPGatewayClient")
struct HTTPGatewayClientTests {
    // MARK: - 请求形状 + 响应解码

    @Test func configRequestAndDecode() async throws {
        let stub = HTTPStub(.json(200, Fixtures.config))
        let cfg = try await stub.client().config()

        let r = try #require(stub.lastRequest)
        #expect(r.httpMethod == "GET")
        #expect(r.url?.path() == "/v1/config")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer tok-123")
        #expect(r.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(r.timeoutInterval == 15)

        #expect(cfg.sim.number == "+8613700001111")
        #expect(cfg.sim.operatorName == "示例移动")
        #expect(cfg.sip?.port == 12840)
        #expect(cfg.sip?.codecs == ["opus", "PCMA", "PCMU"])
        #expect(cfg.sip?.registerExpires == 120)
        #expect(cfg.limits.smsMaxChars == 1000)
        #expect(cfg.features == .init(stream: true, deliveryReport: false))
    }

    @Test func statusDecode() async throws {
        let stub = HTTPStub(.json(200, Fixtures.status))
        let s = try await stub.client().status()
        #expect(stub.lastRequest?.url?.path() == "/v1/status")
        #expect(s.modem == ModemStatus(online: true, operatorName: "EXAMPLE MOBILE", rat: "LTE", signalBars: 4, imsRegistered: true, inCall: false))
        #expect(s.smsStorage == .init(used: 2, total: 50))
        #expect(s.serverTimestamp == 1797741291749)
        #expect(s.version == "mock-0.1")
    }

    @Test func baseURLWithPathPrefix() async throws {
        let stub = HTTPStub(.json(200, Fixtures.status))
        let client = stub.client(baseURL: URL(string: "https://\(stub.host)/gw/")!)
        _ = try await client.status()
        #expect(stub.lastRequest?.url?.path() == "/gw/v1/status")
    }

    @Test func syncDecodesEveryEventTypeAndDegradesBadOnes() async throws {
        let stub = HTTPStub(.json(200, Fixtures.syncPage))
        let page = try await stub.client().sync(since: "0", limit: 200)

        let url = try #require(stub.lastRequest?.url)
        #expect(url.path() == "/v1/sync")
        #expect(url.query() == "since=0&limit=200")

        // 游标原样保留，不解析（形如 "<epoch>:<seq>"）。
        #expect(page.next == "5f3a9c1e:28")
        #expect(page.hasMore)
        #expect(page.events.map(\.seq) == [1, 16, 24, 25, 26, 27, 28])
        guard case .messageUpsert(let m) = page.events[0].event else {
            Issue.record("第 1 条应是 messageUpsert")
            return
        }
        #expect(m.body == "新工作还习惯吗？")
        #expect(m.direction == .incoming)
        guard case .callUpsert(let c) = page.events[1].event else {
            Issue.record("第 2 条应是 callUpsert")
            return
        }
        #expect(c.duration == 754)
        #expect(page.events[2].event == .threadDelete(peer: "+8613912345678", upToTimestamp: 1797741307982))
        #expect(page.events[3].event == .threadRead(peer: "95588", upToTimestamp: 9999999999999))
        #expect(page.events[4].event == .messageDelete(id: "m_nope"))
        #expect(page.events[5].event == .unknown(type: "contact.upsert"))
        // data 缺字段：只降级这一条，不让整页失败。
        #expect(page.events[6].event == .unknown(type: "message.upsert"))
    }

    @Test func syncToleratesNumericCursorAndMissingHasMore() async throws {
        let stub = HTTPStub(.json(200, #"{"events": [], "next": 42}"#))
        let page = try await stub.client().sync(since: "42", limit: 10)
        #expect(page == SyncPage(events: [], next: "42", hasMore: false))
    }

    @Test func syncEventWithoutSeqFailsThePage() async throws {
        let stub = HTTPStub(.json(200, #"{"events": [{"type": "thread.delete", "data": {"peer": "1"}}], "next": "1", "has_more": false}"#))
        await #expect {
            _ = try await stub.client().sync(since: "0", limit: 10)
        } throws: { error in
            if case GatewayError.decoding = error { return true }
            return false
        }
    }

    @Test func syncCursorIsPercentEncoded() async throws {
        let stub = HTTPStub(.json(200, #"{"events": [], "next": "a+b/c", "has_more": false}"#))
        _ = try await stub.client().sync(since: "a+b/c", limit: 5)
        #expect(stub.lastRequest?.url?.query(percentEncoded: true) == "since=a%2Bb%2Fc&limit=5")
    }

    @Test func sendMessage() async throws {
        let stub = HTTPStub(.json(201, Fixtures.sentMessage))
        let m = try await stub.client().sendMessage(to: "10086", body: "CXYE", clientID: "c-1")

        let r = try #require(stub.lastRequest)
        #expect(r.httpMethod == "POST")
        #expect(r.url?.path() == "/v1/messages")
        #expect(r.value(forHTTPHeaderField: "Content-Type") == "application/json; charset=utf-8")
        let body = try #require(r.jsonBody)
        #expect(body["to"] as? String == "10086")
        #expect(body["body"] as? String == "CXYE")
        #expect(body["client_id"] as? String == "c-1")
        #expect(body.count == 3)

        #expect(m == Message(id: "m_ba21ee3378906677", peer: "10086", direction: .outgoing, body: "CXYE",
                             timestamp: 1797741307982, status: .queued, error: nil, isRead: true, clientID: "c-1"))
    }

    @Test func deleteMessage() async throws {
        let stub = HTTPStub(.empty())
        try await stub.client().deleteMessage(id: "m_1")
        #expect(stub.lastRequest?.httpMethod == "DELETE")
        #expect(stub.lastRequest?.url?.path() == "/v1/messages/m_1")
    }

    @Test func markThreadRead() async throws {
        let stub = HTTPStub(.empty())
        try await stub.client().markThreadRead(peer: "+8613800138000", upToTimestamp: 1797741307982)
        let r = try #require(stub.lastRequest)
        #expect(r.httpMethod == "POST")
        #expect(r.url?.path() == "/v1/threads/read")
        let body = try #require(r.jsonBody)
        #expect(body["peer"] as? String == "+8613800138000")
        #expect((body["up_to_ts"] as? NSNumber)?.int64Value == 1797741307982)
    }

    @Test func deleteThreadEncodesPlusInQueryAndSendsUpperBound() async throws {
        let stub = HTTPStub(.empty())
        try await stub.client().deleteThread(peer: "+8613800138000", upToTimestamp: 1797741307982)
        let r = try #require(stub.lastRequest)
        #expect(r.httpMethod == "DELETE")
        #expect(r.url?.path() == "/v1/threads")
        // `+` 不编码会被服务端解析成空格。
        #expect(r.url?.query(percentEncoded: true) == "peer=%2B8613800138000&up_to_ts=1797741307982")
    }

    @Test func threadDeleteWithoutUpperBoundIsSkipped() async throws {
        // 旧格式（没有 up_to_ts）：按 unknown 跳过，不能当成"全删"。
        let stub = HTTPStub(.json(200, #"{"events": [{"seq": 3, "type": "thread.delete", "data": {"peer": "+8613800138000"}}], "next": "e:3", "has_more": false}"#))
        let page = try await stub.client().sync(since: "0", limit: 10)
        #expect(page.events == [SequencedEvent(seq: 3, event: .unknown(type: "thread.delete"))])
        #expect(page.next == "e:3")
    }

    @Test func markCallsSeen() async throws {
        let stub = HTTPStub(.empty())
        try await stub.client().markCallsSeen(upToTimestamp: 5)
        let r = try #require(stub.lastRequest)
        #expect(r.url?.path() == "/v1/calls/seen")
        #expect((r.jsonBody?["up_to_ts"] as? NSNumber)?.int64Value == 5)
    }

    @Test func getCall() async throws {
        let stub = HTTPStub(.json(200, Fixtures.endedCall))
        let c = try await stub.client().call(id: "c26eaee3-2404-4c2c-be39-a44bc0f511a8")
        #expect(stub.lastRequest?.url?.path() == "/v1/calls/c26eaee3-2404-4c2c-be39-a44bc0f511a8")
        #expect(c.result == .answered)
        #expect(c.direction == .incoming)
        #expect(c.isSeen == false)
        #expect(c.duration == 0.033)
    }

    @Test(arguments: [
        (#"{"state": "ringing"}"#, CallReadyResponse.ringing),
        (#"{"state": "ended", "result": "missed"}"#, .ended(.missed)),
        (#"{"state": "ended", "result": null}"#, .ended(nil)),
        (#"{"state": "ended"}"#, .ended(nil)),
        (#"{"state": "ended", "result": "teleported"}"#, .ended(.failed)),
        // 另一台设备接了：通道消息里的取值，按通话记录的 answered 交出去（CallManager 翻成"已在别处处理"）。
        (#"{"state": "ended", "result": "answered_elsewhere"}"#, .ended(.answered)),
        // 本机已经接通后 ready 才到：网关回这通当前的阶段。
        (#"{"state": "active"}"#, .inProgress),
    ])
    func callReady(json: String, expected: CallReadyResponse) async throws {
        let stub = HTTPStub(.json(200, json))
        let r = try await stub.client().callReady(id: "abc")
        #expect(stub.lastRequest?.httpMethod == "POST")
        #expect(stub.lastRequest?.url?.path() == "/v1/calls/abc/ready")
        #expect(r == expected)
    }

    @Test("不认识的、不是 ended 的 state（以后的网关）：当作这通还在，不是解码失败")
    func callReadyUnknownStateIsStillAlive() async throws {
        let stub = HTTPStub(.json(200, #"{"state": "dancing"}"#))
        #expect(try await stub.client().callReady(id: "abc") == .inProgress)
    }

    @Test func rejectCall() async throws {
        let stub = HTTPStub(.empty())
        try await stub.client().rejectCall(id: "abc")
        #expect(stub.lastRequest?.httpMethod == "POST")
        #expect(stub.lastRequest?.url?.path() == "/v1/calls/abc/reject")
    }

    @Test func hangUpCall() async throws {
        let stub = HTTPStub(.empty())
        try await stub.client().hangUpCall(id: "abc")
        #expect(stub.lastRequest?.httpMethod == "POST")
        #expect(stub.lastRequest?.url?.path() == "/v1/calls/abc/hangup")
    }

    @Test func updateDeviceOmitsNilFields() async throws {
        let stub = HTTPStub(.empty())
        try await stub.client().updateDevice(DeviceInfo(name: "iPhone", voipToken: "abcd", pushEnvironment: .sandbox))
        let r = try #require(stub.lastRequest)
        #expect(r.httpMethod == "PUT")
        #expect(r.url?.path() == "/v1/device")
        let body = try #require(r.jsonBody)
        #expect(body.keys.sorted() == ["name", "push_env", "voip_token"])
        #expect(body["push_env"] as? String == "sandbox")
    }

    /// app 启动时只报 name 和 app_version；服务端按字段合并，没带的推送字段保持不变。
    @Test func updateDeviceWithNameAndVersionOnly() async throws {
        let stub = HTTPStub(.empty())
        try await stub.client().updateDevice(DeviceInfo(name: "iPhone", appVersion: "1.0 (12)"))
        let body = try #require(stub.lastRequest?.jsonBody)
        #expect(body.keys.sorted() == ["app_version", "name"])
        #expect(body["app_version"] as? String == "1.0 (12)")
    }

    @Test func unpair() async throws {
        let stub = HTTPStub(.empty())
        try await stub.client().unpair()
        #expect(stub.lastRequest?.httpMethod == "DELETE")
        #expect(stub.lastRequest?.url?.path() == "/v1/device")
    }

    @Test func pathSegmentsAreEscaped() async throws {
        let stub = HTTPStub(.empty())
        try await stub.client().deleteMessage(id: "a/b c")
        #expect(stub.lastRequest?.url?.path(percentEncoded: true) == "/v1/messages/a%2Fb%20c")
    }

    // MARK: - mock 的假 SIP 通道

    @Test func mockDial() async throws {
        let stub = HTTPStub(.json(201, Fixtures.liveCall))
        let c = try await stub.client().mockDial(to: "+8613800138000", callID: "aaaaaaaa-1111-2222-3333-444444444444")
        let r = try #require(stub.lastRequest)
        #expect(r.httpMethod == "POST")
        #expect(r.url?.path() == "/mock/sip/dial")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer tok-123")
        let body = try #require(r.jsonBody)
        #expect(body["to"] as? String == "+8613800138000")
        #expect(body["call_id"] as? String == "aaaaaaaa-1111-2222-3333-444444444444")
        #expect(c.isLive)
        #expect(c.direction == .outgoing)
    }

    @Test func mockAnswerHangupDTMF() async throws {
        let stub = HTTPStub(.empty())
        let client = stub.client()
        try await client.mockAnswer(callID: "x1")
        try await client.mockHangup(callID: "x1")
        try await client.mockSendDTMF(callID: "x1", digits: "1#")
        let paths = stub.requests.map { "\($0.httpMethod!) \($0.url!.path())" }
        #expect(paths == [
            "POST /mock/sip/calls/x1/answer",
            "POST /mock/sip/calls/x1/hangup",
            "POST /mock/sip/calls/x1/dtmf",
        ])
        #expect(stub.lastRequest?.jsonBody?["digits"] as? String == "1#")
    }

    @Test func mockDialEmergencyBlocked() async throws {
        let stub = HTTPStub(.json(403, #"{"error": {"code": "emergency_blocked", "message": "紧急号码不能经网关拨出"}}"#))
        await #expect(throws: GatewayError.server(status: 403, code: "emergency_blocked", message: "紧急号码不能经网关拨出")) {
            _ = try await stub.client().mockDial(to: "110", callID: "x")
        }
    }

    // MARK: - 错误映射

    @Test(arguments: [
        (401, #"{"error": {"code": "unauthorized", "message": "token 无效"}}"#, GatewayError.unauthorized),
        (401, "", .unauthorized),
        (410, #"{"error": {"code": "cursor_expired", "message": "x"}}"#, .cursorExpired),
        (503, #"{"error": {"code": "modem_offline", "message": "模块不在线"}}"#, .modemOffline),
        (503, #"{"error": {"code": "maintenance", "message": "维护中"}}"#, .server(status: 503, code: "maintenance", message: "维护中")),
        (409, #"{"error": {"code": "busy", "message": "通话中"}}"#, .busy),
        (409, #"{"error": {"code": "call_ended", "message": "通话已结束", "call": {}}}"#, .server(status: 409, code: "call_ended", message: "通话已结束")),
        (400, #"{"error": {"code": "bad_request", "message": "缺少字段"}}"#, .server(status: 400, code: "bad_request", message: "缺少字段")),
        (502, "<html>Bad Gateway</html>", .server(status: 502, code: "http_502", message: HTTPURLResponse.localizedString(forStatusCode: 502))),
    ])
    func httpErrorMapping(status: Int, body: String, expected: GatewayError) async throws {
        let stub = HTTPStub(.json(status, body))
        await #expect(throws: expected) {
            _ = try await stub.client().status()
        }
    }

    @Test func retryability() {
        #expect(GatewayError.modemOffline.isRetryable)
        #expect(GatewayError.server(status: 503, code: "x", message: "").isRetryable)
        #expect(!GatewayError.server(status: 400, code: "x", message: "").isRetryable)
        #expect(!GatewayError.unauthorized.isRetryable)
        // 限流和反代超时：稍后重试，而不是当成服务端明确拒绝。
        #expect(GatewayError.server(status: 429, code: "rate_limited", message: "").isRetryable)
        #expect(GatewayError.server(status: 408, code: "http_408", message: "").isRetryable)
        #expect(!GatewayError.server(status: 404, code: "not_found", message: "").isRetryable)
    }

    @Test func malformedSuccessBodyIsDecodingError() async throws {
        let stub = HTTPStub(.json(200, #"{"modem": "nope"}"#))
        await #expect {
            _ = try await stub.client().status()
        } throws: { error in
            if case GatewayError.decoding = error { return true }
            return false
        }
    }

    @Test(arguments: [URLError.Code.timedOut, .notConnectedToInternet, .cannotConnectToHost, .secureConnectionFailed])
    func transportErrors(code: URLError.Code) async throws {
        let stub = HTTPStub(error: URLError(code))
        await #expect {
            _ = try await stub.client().status()
        } throws: { error in
            guard case GatewayError.transport(let msg) = error else { return false }
            // 不能把 URL（可能含号码）带进错误信息。
            return !msg.contains(stub.host)
        }
    }

    @Test func cancellationIsNotATransportError() async throws {
        let stub = HTTPStub(error: URLError(.cancelled))
        await #expect(throws: CancellationError.self) {
            _ = try await stub.client().status()
        }
    }
}
