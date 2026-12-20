import Foundation
import Testing
@testable import SimlinkCore

/// 对着真正跑起来的 mock-gateway 走一遍全流程。默认跳过；要跑时：
///
///     python3 mock-gateway/mock_gateway.py --host 127.0.0.1 --port 18787 &
///     SIMLINK_MOCK_URL=http://127.0.0.1:18787 swift test --filter MockGatewayIntegration
///
/// 每个用例开头都会 `POST /admin/reset`，会清掉 mock 里的状态。
@Suite(
    "MockGatewayIntegration",
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["SIMLINK_MOCK_URL"] != nil),
    .timeLimit(.minutes(1))
)
struct MockGatewayIntegrationTests {
    let base = URL(string: ProcessInfo.processInfo.environment["SIMLINK_MOCK_URL"] ?? "http://127.0.0.1:18787")!

    struct AdminPair: Decodable { var link: String }

    func admin(_ path: String, _ body: String = "{}") async throws -> Data {
        var r = URLRequest(url: base.appending(path: path))
        r.httpMethod = path == "admin/pair" ? "GET" : "POST"
        if r.httpMethod == "POST" { r.httpBody = Data(body.utf8) }
        return try await URLSession.shared.data(for: r).0
    }

    func paired() async throws -> (HTTPGatewayClient, Credentials) {
        _ = try await admin("admin/reset")
        let link = try JSONDecoder().decode(AdminPair.self, from: try await admin("admin/pair")).link
        let creds = try await Pairing.pair(link: try PairingLink(string: link), deviceName: "integration")
        return (HTTPGatewayClient(credentials: creds), creds)
    }

    /// 从事件流里一直读，直到出现满足条件的事件。
    func waitFor(_ it: inout AsyncStream<GatewayEvent>.Iterator, _ match: (GatewayEvent) -> Bool) async -> GatewayEvent? {
        while let e = await it.next() {
            if match(e) { return e }
        }
        return nil
    }

    @Test func restAPIs() async throws {
        let (client, _) = try await paired()
        let cfg = try await client.config()
        #expect(cfg.sip.transport == "tls")
        let status = try await client.status()
        #expect(status.modem.online)

        // 全量同步，种子里每条都要能解出来（不应出现 unknown）。
        var cursor = SyncPage.initialCursor
        var events: [SequencedEvent] = []
        while true {
            let page = try await client.sync(since: cursor, limit: 7)
            events += page.events
            cursor = page.next
            if !page.hasMore { break }
        }
        #expect(events.count > 20)
        #expect(!events.contains { if case .unknown = $0.event { true } else { false } })
        // 游标是 "<epoch>:<seq>"；app 只当不透明字符串用，这里只是确认 mock 真的带了 epoch。
        #expect(cursor.contains(":"))

        // 幂等发送。
        let a = try await client.sendMessage(to: "10086", body: "CXYE", clientID: "it-1")
        let b = try await client.sendMessage(to: "10086", body: "CXYE", clientID: "it-1")
        #expect(a.id == b.id)

        try await client.markThreadRead(peer: "+8613800138000", upToTimestamp: Date().millisecondsSince1970)

        // 删会话带界限：只删到本地见过的最后一条，之后新发的保留。
        let victim = "+8613912345678"
        let seen = events.compactMap { e -> Int64? in
            if case .messageUpsert(let m) = e.event, m.peer == victim { m.timestamp } else { nil }
        }
        let upTo = try #require(seen.max())
        let fresh = try await client.sendMessage(to: victim, body: "删除之后的新消息", clientID: "it-2")
        #expect(fresh.timestamp > upTo)
        try await client.deleteThread(peer: victim, upToTimestamp: upTo)
        let tail = try await client.sync(since: cursor, limit: 500)
        #expect(tail.events.contains { $0.event == .threadDelete(peer: victim, upToTimestamp: upTo) })

        try await client.markCallsSeen(upToTimestamp: Date().millisecondsSince1970)
        try await client.deleteMessage(id: "m_does_not_exist")

        // 认不出的游标、seq 超前的游标都是 410。
        let epoch = try #require(cursor.split(separator: ":").first)
        for bad in ["999999", "\(epoch):999999", "nope"] {
            await #expect(throws: GatewayError.cursorExpired) {
                _ = try await client.sync(since: bad, limit: 10)
            }
        }
        // 重置后 epoch 变了：旧游标即使 seq 不超前也失效，不会静默漏事件。
        _ = try await admin("admin/reset")
        await #expect(throws: GatewayError.cursorExpired) {
            _ = try await client.sync(since: "\(epoch):1", limit: 10)
        }
        // 紧急号码默认照常拨出（只有 --block-emergency 时才 403），app 不依赖服务端拒绝。
        let emergencyID = UUID().uuidString.lowercased()
        _ = try await client.mockDial(to: "+86 110", callID: emergencyID)
        try await client.mockHangup(callID: emergencyID)
        try await client.updateDevice(DeviceInfo(name: "it", voipToken: "abcdef0123456789"))
    }

    /// 隐藏号码会话（peer 为空串）也能标已读、删会话。
    @Test func hiddenPeerThreadOperations() async throws {
        let (client, _) = try await paired()
        _ = try await admin("admin/sms", #"{"from":"anonymous","body":"无主叫短信"}"#)
        let page = try await client.sync(since: SyncPage.initialCursor, limit: 500)
        let hidden = page.events.compactMap { e -> Message? in
            if case .messageUpsert(let m) = e.event, m.peer.isEmpty { m } else { nil }
        }
        let upTo = try #require(hidden.map(\.timestamp).max())
        try await client.markThreadRead(peer: "", upToTimestamp: upTo)
        try await client.deleteThread(peer: "", upToTimestamp: upTo)
        let tail = try await client.sync(since: page.next, limit: 500)
        #expect(tail.events.contains { $0.event == .threadRead(peer: "", upToTimestamp: upTo) })
        #expect(tail.events.contains { $0.event == .threadDelete(peer: "", upToTimestamp: upTo) })
    }

    /// 号码规范化、收件号码校验、紧急号码判定与 app 一致。
    @Test func numberRules() async throws {
        let (client, _) = try await paired()
        #expect(try await client.sendMessage(to: "0065 9123 4567", body: "hi", clientID: "n-1").peer == "+6591234567")
        #expect(try await client.sendMessage(to: "+86 (0)10 6234 5678", body: "hi", clientID: "n-2").peer == "+861062345678")
        #expect(try await client.sendMessage(to: "１３８００１３８０００", body: "hi", clientID: "n-3").peer == "+8613800138000")
        for bad in ["Apple", "abc!!", "12"] {
            await #expect(throws: GatewayError.server(status: 400, code: "bad_request", message: "号码不合法")) {
                _ = try await client.sendMessage(to: bad, body: "x", clientID: "bad-\(bad)")
            }
        }
        // 默认不拒绝紧急号码（--block-emergency 才拒），拨出后立刻挂断。
        for emergency in ["021-110", "+86 21 119", "0755120", "１１０"] {
            let emergencyID = UUID().uuidString.lowercased()
            _ = try await client.mockDial(to: emergency, callID: emergencyID)
            try await client.mockHangup(callID: emergencyID)
        }
        // 普通号码里含 110 不能误拦（只看是否被 403，拨出后立刻挂断）。
        let id = UUID().uuidString.lowercased()
        _ = try await client.mockDial(to: "0755 1101234", callID: id)
        try await client.mockHangup(callID: id)
    }

    /// 模块读不到的字段为 null 时，配置和状态照样能解出来。
    @Test func unreadableModemFields() async throws {
        let (client, _) = try await paired()
        _ = try await admin("admin/modem", #"{"unreadable":true}"#)
        let cfg = try await client.config()
        #expect(cfg.sim.number == nil && cfg.sim.operatorName == nil)
        let status = try await client.status()
        #expect(status.modem.operatorName == nil && status.modem.signalBars == nil && status.modem.rat == nil)
        #expect(status.smsStorage == nil)
        _ = try await admin("admin/modem", #"{"unreadable":false}"#)
        #expect(try await client.config().sim.number == "+8613700001111")
    }

    @Test func incomingCallFlow() async throws {
        let (client, creds) = try await paired()
        let stream = GatewayEventStream(credentials: creds)
        var it = stream.subscribe().makeAsyncIterator()
        stream.start()
        #expect(await it.next() == .connected)

        _ = try await admin("admin/call", #"{"from":"+8613800138000","ring_seconds":30}"#)
        guard case .call(let ringing)? = await waitFor(&it, { if case .call = $0 { true } else { false } }) else {
            Issue.record("没收到 call 事件")
            return
        }
        #expect(ringing.isLive)
        #expect(try await client.callReady(id: ringing.id) == .ringing)
        #expect(await waitFor(&it, { $0 == .mockSIP(.invite(callID: ringing.id)) }) != nil)

        try await client.mockAnswer(callID: ringing.id)
        try await client.mockSendDTMF(callID: ringing.id, digits: "1")
        try await client.mockHangup(callID: ringing.id)
        try await client.mockHangup(callID: ringing.id) // 幂等
        let ended = await waitFor(&it) { if case .call(let c) = $0 { c.id == ringing.id && !c.isLive } else { false } }
        guard case .call(let final)? = ended else {
            Issue.record("没收到结束的 call 事件")
            return
        }
        #expect(final.result == .answered)
        #expect(try await client.callReady(id: ringing.id) == .ended(.answered))
        stream.stop()
    }

    /// app 被杀后重启、对账让还在振铃的来电重新振铃：上次的 INVITE 送去的连接已经断了，再 ready 要重发（api.md 6.1 要点 3）。
    @Test func readyAfterReconnectReinvites() async throws {
        let (client, creds) = try await paired()
        let first = GatewayEventStream(credentials: creds)
        var it1 = first.subscribe().makeAsyncIterator()
        first.start()
        #expect(await it1.next() == .connected)
        _ = try await admin("admin/call", #"{"from":"+8613800138000","ring_seconds":30}"#)
        guard case .call(let ringing)? = await waitFor(&it1, { if case .call = $0 { true } else { false } }) else {
            Issue.record("没收到 call 事件")
            return
        }
        #expect(try await client.callReady(id: ringing.id) == .ringing)
        #expect(await waitFor(&it1, { $0 == .mockSIP(.invite(callID: ringing.id)) }) != nil)
        first.stop()
        // mock 每秒检查一次连接是否已关。
        try await Task.sleep(for: .seconds(2))

        let second = GatewayEventStream(credentials: creds)
        var it2 = second.subscribe().makeAsyncIterator()
        second.start()
        #expect(await it2.next() == .connected)
        #expect(try await client.callReady(id: ringing.id) == .ringing)
        #expect(await waitFor(&it2, { $0 == .mockSIP(.invite(callID: ringing.id)) }) != nil)
        try await client.hangUpCall(id: ringing.id)
        second.stop()
    }

    @Test func outgoingCallFlow() async throws {
        let (client, creds) = try await paired()
        let stream = GatewayEventStream(credentials: creds)
        var it = stream.subscribe().makeAsyncIterator()
        stream.start()
        #expect(await it.next() == .connected)

        let id = UUID().uuidString.lowercased()
        let rec = try await client.mockDial(to: "+8613800138000", callID: id)
        #expect(rec.id == id && rec.direction == .outgoing && rec.isLive)
        await #expect(throws: GatewayError.busy) {
            _ = try await client.mockDial(to: "10086", callID: UUID().uuidString.lowercased())
        }
        #expect(await waitFor(&it, { $0 == .mockSIP(.ringing(callID: id)) }) != nil)
        #expect(await waitFor(&it, { $0 == .mockSIP(.answered(callID: id)) }) != nil)
        try await client.mockHangup(callID: id)
        #expect(try await client.call(id: id).result == .answered)

        // 被叫以 0000 结尾：对方忙。
        let busyID = UUID().uuidString.lowercased()
        _ = try await client.mockDial(to: "13800000000", callID: busyID)
        #expect(await waitFor(&it, { $0 == .mockSIP(.ended(callID: busyID, result: .busy)) }) != nil)
        stream.stop()
    }
}
