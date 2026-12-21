import Foundation
import Synchronization
import Testing
@testable import SimlinkCore

@Suite("GatewayEventStream 事件映射")
struct GatewayEventMappingTests {
    typealias E = SSEParser.Event

    @Test func syncHint() {
        #expect(GatewayEventStream.map(E(event: "sync", data: #"{"seq": 42}"#)) == .syncHint(seq: 42))
        // 数据坏了也当作"该同步了"。
        #expect(GatewayEventStream.map(E(event: "sync", data: "garbage")) == .syncHint(seq: nil))
        #expect(GatewayEventStream.map(E(event: "sync", data: "{}")) == .syncHint(seq: nil))
    }

    @Test func modemStatus() {
        let data = #"{"modem": {"online": false, "operator": "EXAMPLE MOBILE", "rat": "LTE", "signal_bars": 4, "ims_registered": true, "in_call": false}}"#
        #expect(GatewayEventStream.map(E(event: "status", data: data))
                == .modem(ModemStatus(online: false, operatorName: "EXAMPLE MOBILE", rat: "LTE", signalBars: 4, imsRegistered: true)))
    }

    @Test func call() throws {
        guard case .call(let c) = GatewayEventStream.map(E(event: "call", data: Fixtures.liveCall)) else {
            Issue.record("应映射为 .call")
            return
        }
        #expect(c.id == "aaaaaaaa-1111-2222-3333-444444444444")
        #expect(c.isLive)
    }

    @Test(arguments: [
        (#"{"type": "invite", "call_id": "c1", "result": null}"#, MockSIPEvent.invite(callID: "c1")),
        (#"{"type": "ringing", "call_id": "c1", "result": null}"#, .ringing(callID: "c1")),
        (#"{"type": "answered", "call_id": "c1"}"#, .answered(callID: "c1")),
        (#"{"type": "ended", "call_id": "c1", "result": "busy"}"#, .ended(callID: "c1", result: .busy)),
        (#"{"type": "ended", "call_id": "c1", "result": null}"#, .ended(callID: "c1", result: nil)),
    ])
    func mockSIP(data: String, expected: MockSIPEvent) {
        #expect(GatewayEventStream.map(E(event: "mock.sip", data: data)) == .mockSIP(expected))
    }

    @Test func unknownOrBrokenIsIgnored() {
        #expect(GatewayEventStream.map(E(event: "message", data: "hi")) == nil)
        #expect(GatewayEventStream.map(E(event: "future.thing", data: "{}")) == nil)
        #expect(GatewayEventStream.map(E(event: "call", data: "{}")) == nil)
        #expect(GatewayEventStream.map(E(event: "status", data: "[]")) == nil)
        #expect(GatewayEventStream.map(E(event: "mock.sip", data: #"{"type": "transfer", "call_id": "c1"}"#)) == nil)
    }
}

@Suite("GatewayEventStream 退避")
struct GatewayEventStreamBackoffTests {
    @Test func exponentialWithCapNoJitter() {
        let c = GatewayEventStream.Configuration(jitter: 0)
        let seconds = (0..<8).map { GatewayEventStream.backoff(attempt: $0, configuration: c, random: 0.5) }
        #expect(seconds == [1, 2, 4, 8, 16, 30, 30, 30].map { Duration.seconds($0) })
        #expect(GatewayEventStream.backoff(attempt: 1000, configuration: c, random: 0) == .seconds(30))
    }

    @Test func jitterStaysInBounds() {
        let c = GatewayEventStream.Configuration(jitter: 0.2)
        #expect(GatewayEventStream.backoff(attempt: 2, configuration: c, random: 0) == .milliseconds(3200))
        #expect(GatewayEventStream.backoff(attempt: 2, configuration: c, random: 0.5) == .seconds(4))
        #expect(GatewayEventStream.backoff(attempt: 2, configuration: c, random: 0.999_999) <= .milliseconds(4800))
        // 抖动后也不超过上限。
        #expect(GatewayEventStream.backoff(attempt: 10, configuration: c, random: 0.999) == .seconds(30))
        #expect(GatewayEventStream.backoff(attempt: 10, configuration: c, random: 0) == .seconds(24))
    }
}

@Suite("GatewayEventStream 连接", .timeLimit(.minutes(1)))
struct GatewayEventStreamTests {
    static let config = GatewayEventStream.Configuration(jitter: 0)

    func make(
        _ script: [FakeEventTransport.Step] = [],
        onUnauthorized: (@Sendable () -> Void)? = nil
    ) -> (GatewayEventStream, FakeEventTransport, ManualClock) {
        let transport = FakeEventTransport(script)
        let clock = ManualClock()
        let stream = GatewayEventStream(
            transport: transport, configuration: Self.config, clock: clock, onUnauthorized: onUnauthorized
        )
        return (stream, transport, clock)
    }

    @Test func connectsAndDeliversEvents() async {
        let (stream, transport, _) = make()
        var next = Next(stream.subscribe())
        stream.start()
        #expect(await next() == .connected)
        #expect(stream.state == .connected)

        transport.send(": connected\n\n")
        transport.send("event: sync\ndata: {\"seq\":7}\n\n")
        transport.send("event: status\ndata: {\"modem\":{\"online\":true,\"ims_registered\":false,\"in_call\":true}}\n\n")
        transport.send("event: whatever\ndata: {}\n\nevent: mock.sip\ndata: {\"type\":\"invite\",\"call_id\":\"c9\"}\n\n")
        #expect(await next() == .syncHint(seq: 7))
        #expect(await next() == .modem(ModemStatus(online: true, imsRegistered: false, inCall: true)))
        #expect(await next() == .mockSIP(.invite(callID: "c9")))
        stream.stop()
        #expect(await next() == .disconnected)
    }

    @Test func eventsAreFannedOutToAllSubscribers() async {
        let (stream, transport, _) = make()
        var a = Next(stream.subscribe())
        var b = Next(stream.subscribe())
        stream.start()
        #expect(await a() == .connected)
        #expect(await b() == .connected)
        transport.send("event: sync\ndata: {\"seq\":1}\n\n")
        #expect(await a() == .syncHint(seq: 1))
        #expect(await b() == .syncHint(seq: 1))
        #expect(transport.openCount == 1)
        stream.stop()
    }

    @Test func lateSubscriberGetsConnectedImmediately() async {
        let (stream, _, _) = make()
        var first = Next(stream.subscribe())
        stream.start()
        #expect(await first() == .connected)

        var late = Next(stream.subscribe())
        #expect(await late() == .connected)
        stream.stop()
    }

    @Test func reconnectsWithExponentialBackoffAndResetsAfterSuccess() async {
        struct Boom: Error {}
        let (stream, transport, clock) = make([.fail(Boom()), .fail(Boom()), .fail(Boom()), .connect])
        var states = Next(stream.stateUpdates())
        #expect(await states() == .stopped)
        stream.start()
        #expect(await states() == .connecting)

        // 1s → 2s → 4s，然后连上。
        var t: Duration = .zero
        for expected in [1, 2, 4] {
            #expect(await states() == .waitingToReconnect(retryIn: .seconds(expected)))
            await clock.waitForSleeper(at: t + .seconds(expected))
            clock.advance(by: .seconds(expected))
            t += .seconds(expected)
            #expect(await states() == .connecting)
        }
        #expect(await states() == .connected)
        #expect(transport.openCount == 4)

        // 连上并稳定了 10 秒之后断开：退避从 1s 重新开始。
        await clock.waitForSleeper(at: t + .seconds(45))
        clock.advance(by: .seconds(10))
        transport.close(throwing: URLError(.networkConnectionLost))
        #expect(await states() == .waitingToReconnect(retryIn: .seconds(1)))
        stream.stop()
    }

    /// 反代返回 200 后立刻断开、什么也没发：不能算连上过，退避照常翻倍。
    @Test func connectionsClosedImmediatelyKeepBackingOff() async {
        let (stream, transport, clock) = make()
        var states = Next(stream.stateUpdates())
        #expect(await states() == .stopped)
        stream.start()
        var t: Duration = .zero
        for expected in [1, 2, 4, 8, 16, 30, 30] {
            #expect(await states() == .connecting)
            #expect(await states() == .connected)
            await clock.waitForSleeper(at: t + .seconds(45))
            transport.close()
            #expect(await states() == .waitingToReconnect(retryIn: .seconds(expected)))
            await clock.waitForSleeper(at: t + .seconds(expected))
            clock.advance(by: .seconds(expected))
            t += .seconds(expected)
        }
        stream.stop()
    }

    /// 收到过一条注释（如 `: connected`）就算真正连上过，断开后退避重置。
    @Test func receivingACommentResetsBackoff() async {
        struct Boom: Error {}
        let (stream, transport, clock) = make([.fail(Boom()), .fail(Boom())])
        var states = Next(stream.stateUpdates())
        var events = Next(stream.subscribe())
        #expect(await states() == .stopped)
        stream.start()
        #expect(await states() == .connecting)
        var t: Duration = .zero
        for expected in [1, 2] {
            #expect(await states() == .waitingToReconnect(retryIn: .seconds(expected)))
            await clock.waitForSleeper(at: t + .seconds(expected))
            clock.advance(by: .seconds(expected))
            t += .seconds(expected)
            #expect(await states() == .connecting)
        }
        #expect(await states() == .connected)
        #expect(await events() == .connected)
        transport.send(": connected\n\n")
        // 注释不产生事件：补一条 sync 当同步点，确认前面的注释已经读到。
        transport.send("event: sync\ndata: {}\n\n")
        #expect(await events() == .syncHint(seq: nil))
        transport.close()
        #expect(await states() == .waitingToReconnect(retryIn: .seconds(1)))
        stream.stop()
    }

    @Test func serverCloseTriggersDisconnectAndReconnect() async {
        let (stream, transport, clock) = make()
        var events = Next(stream.subscribe())
        stream.start()
        #expect(await events() == .connected)

        transport.close()
        #expect(await events() == .disconnected)
        await clock.waitForSleeper(at: .seconds(1))
        #expect(transport.openCount == 1)
        clock.advance(by: .seconds(1))
        #expect(await events() == .connected)
        #expect(transport.openCount == 2)
        stream.stop()
    }

    @Test func idleTimeoutKillsSilentConnection() async {
        let (stream, transport, clock) = make()
        var events = Next(stream.subscribe())
        stream.start()
        #expect(await events() == .connected)

        // 看门狗挂在 45s。到 44s 来一条数据，计时重置到 44+45=89s。
        await clock.waitForSleeper(at: .seconds(45))
        clock.advance(by: .seconds(44))
        transport.send("event: sync\ndata: {\"seq\":1}\n\n")
        #expect(await events() == .syncHint(seq: 1))
        clock.advance(by: .seconds(1)) // 45s：看门狗醒来，发现有新数据，重新挂到 89s
        await clock.waitForSleeper(at: .seconds(89))
        #expect(stream.state == .connected)

        clock.advance(by: .seconds(44)) // 89s：静默满 45 秒
        #expect(await events() == .disconnected)
        await transport.waitForTerminated(1)
        await clock.waitForSleeper(at: .seconds(90))
        clock.advance(by: .seconds(1))
        #expect(await events() == .connected)
        #expect(transport.openCount == 2)
        stream.stop()
    }

    @Test func keepaliveCommentsCountAsActivity() async {
        let (stream, transport, clock) = make()
        var events = Next(stream.subscribe())
        stream.start()
        #expect(await events() == .connected)

        await clock.waitForSleeper(at: .seconds(45))
        clock.advance(by: .seconds(30))
        transport.send(": keepalive\n\n")
        // 注释不产生事件，没法直接等它被读到；补一条 sync 当同步点（它在 keepalive 之后到达）。
        transport.send("event: sync\ndata: {}\n\n")
        #expect(await events() == .syncHint(seq: nil))
        clock.advance(by: .seconds(15))
        await clock.waitForSleeper(at: .seconds(75))
        #expect(stream.state == .connected)
        stream.stop()
    }

    @Test func unauthorizedStopsReconnecting() async {
        let calls = Mutex(0)
        let (stream, transport, clock) = make([.fail(GatewayError.unauthorized)], onUnauthorized: {
            calls.withLock { $0 += 1 }
        })
        var states = Next(stream.stateUpdates())
        #expect(await states() == .stopped)
        stream.start()
        #expect(await states() == .connecting)
        #expect(await states() == .unauthorized)
        #expect(calls.withLock { $0 } == 1)

        clock.advance(by: .seconds(120))
        #expect(clock.deadlines.isEmpty)
        #expect(transport.openCount == 1)

        // 重新配对后可以再次启动。
        stream.start()
        #expect(await states() == .connecting)
        #expect(await states() == .connected)
        #expect(transport.openCount == 2)
        stream.stop()
    }

    @Test func unauthorizedAfterBeingConnectedSendsDisconnected() async {
        let (stream, transport, clock) = make([.connect, .fail(GatewayError.unauthorized)])
        var events = Next(stream.subscribe())
        stream.start()
        #expect(await events() == .connected)
        transport.close()
        #expect(await events() == .disconnected)
        await clock.waitForSleeper(at: .seconds(1))
        clock.advance(by: .seconds(1))
        await transport.waitForOpenCount(2)
        var states = Next(stream.stateUpdates())
        var s = await states()
        while s != .unauthorized { s = await states() }
        #expect(stream.state == .unauthorized)
    }

    @Test func stopClosesConnectionAndStopsRetrying() async {
        let (stream, transport, clock) = make()
        var events = Next(stream.subscribe())
        stream.start()
        #expect(await events() == .connected)
        stream.stop()
        #expect(await events() == .disconnected)
        #expect(stream.state == .stopped)
        await transport.waitForTerminated(1)
        clock.advance(by: .seconds(600))
        #expect(transport.openCount == 1)

        // stop 之后订阅仍然有效，再 start 能继续收事件。
        stream.start()
        #expect(await events() == .connected)
        stream.stop()
    }

    @Test func reconnectNowSkipsBackoff() async {
        struct Boom: Error {}
        let (stream, transport, clock) = make([.fail(Boom())])
        var states = Next(stream.stateUpdates())
        #expect(await states() == .stopped)
        stream.start()
        #expect(await states() == .connecting)
        #expect(await states() == .waitingToReconnect(retryIn: .seconds(1)))
        await clock.waitForSleeper(at: .seconds(1))

        stream.reconnectNow()
        #expect(await states() == .stopped)
        #expect(await states() == .connecting)
        #expect(await states() == .connected)
        #expect(transport.openCount == 2)
        stream.stop()
    }

    @Test func startIsIdempotent() async {
        let (stream, transport, _) = make()
        var events = Next(stream.subscribe())
        stream.start()
        stream.start()
        #expect(await events() == .connected)
        stream.start()
        transport.send("event: sync\ndata: {\"seq\":1}\n\n")
        #expect(await events() == .syncHint(seq: 1))
        #expect(transport.openCount == 1)
        stream.stop()
    }
}

@Suite("URLSessionEventStreamTransport")
struct URLSessionEventStreamTransportTests {
    @Test func streamsBodyChunks() async throws {
        let body = ": connected\n\nevent: sync\ndata: {\"seq\":3}\n\n"
        let stub = HTTPStub(StubResponse(status: 200, headers: ["Content-Type": "text/event-stream"],
                                         chunks: [Data(body.utf8)]))
        let transport = URLSessionEventStreamTransport(credentials: stub.credentials(), session: HTTPStub.session)
        let chunks = try await transport.open()

        let r = try #require(stub.lastRequest)
        #expect(r.httpMethod == "GET")
        #expect(r.url?.path() == "/v1/stream")
        #expect(r.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer tok-123")

        var parser = SSEParser()
        var events: [SSEParser.Event] = []
        for try await c in chunks { events += parser.feed(c) }
        #expect(events == [SSEParser.Event(event: "sync", data: #"{"seq":3}"#)])
    }

    @Test func unauthorized() async {
        let stub = HTTPStub(.json(401, #"{"error": {"code": "unauthorized", "message": "x"}}"#))
        let transport = URLSessionEventStreamTransport(credentials: stub.credentials(), session: HTTPStub.session)
        await #expect(throws: GatewayError.unauthorized) {
            _ = try await transport.open()
        }
    }

    @Test func serverError() async {
        let stub = HTTPStub(.json(503, #"{"error": {"code": "modem_offline", "message": "x"}}"#))
        let transport = URLSessionEventStreamTransport(credentials: stub.credentials(), session: HTTPStub.session)
        await #expect(throws: GatewayError.modemOffline) {
            _ = try await transport.open()
        }
    }
}
