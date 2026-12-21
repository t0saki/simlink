import CryptoKit
import Foundation
import Testing
@testable import SimlinkCore

/// 对着真正跑起来的 mock-gateway 走一遍全流程。默认跳过；要跑时：
///
///     python3 mock-gateway/mock_gateway.py --host 127.0.0.1 --port 18787 &
///     SIMLINK_MOCK_URL=http://127.0.0.1:18787 swift test --filter MockGatewayIntegration
///
/// 每个用例开头都会 `POST /admin/reset`，会清掉 mock 里的状态。
///
/// `SIMLINK_MOCK_URL` 也可以指向 Go 网关带 `-dev-admin` 的局域网监听（`scripts/interop.sh` 会这么跑）。
/// Go 网关没有 mock 专有的东西：`/admin/reset`、种子数据、`/mock/sip/*` 和 `mock.sip` 事件、
/// `/admin/modem` 的 `unreadable`、带请求细节的推送记录（api.md 第 8 节）。用到它们的用例只在 mock 上跑，
/// 其余（接口契约本身）两边都跑。
@Suite(
    "MockGatewayIntegration",
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["SIMLINK_MOCK_URL"] != nil),
    .timeLimit(.minutes(1))
)
struct MockGatewayIntegrationTests {
    let base = URL(string: ProcessInfo.processInfo.environment["SIMLINK_MOCK_URL"] ?? "http://127.0.0.1:18787")!

    struct AdminPair: Decodable { var link: String }

    /// 对面是 Python mock 还是 Go 网关：只有 Go 网关的 `-dev-admin` 有 `GET /admin/sim`（模拟模块的记录）。
    static func isPythonMock() async -> Bool {
        guard let raw = ProcessInfo.processInfo.environment["SIMLINK_MOCK_URL"],
              let url = URL(string: raw.hasSuffix("/") ? raw + "admin/sim" : raw + "/admin/sim"),
              let (_, response) = try? await URLSession.shared.data(from: url)
        else { return true }
        return (response as? HTTPURLResponse)?.statusCode != 200
    }

    /// 只在 Python mock 上跑的用例（Go 网关没有对应的 mock 专有接口或种子数据）。
    static let mockOnly = ConditionTrait.enabled("只在 Python mock 上跑（mock 专有接口或种子数据）") {
        await isPythonMock()
    }

    /// 每次运行不同：Go 网关不会被重置，固定的 client_id 会撞上上一次运行留下的消息。
    let run = UUID().uuidString.prefix(8)

    func admin(_ path: String, _ body: String = "{}") async throws -> Data {
        // 带查询串的路径（admin/pushes?settle=1）不能走 appending(path:)，问号会被编码
        let root = base.absoluteString.hasSuffix("/") ? base.absoluteString : base.absoluteString + "/"
        var r = URLRequest(url: URL(string: root + path)!)
        r.httpMethod = path.hasPrefix("admin/pair") || path.hasPrefix("admin/pushes") ? "GET" : "POST"
        if r.httpMethod == "POST" { r.httpBody = Data(body.utf8) }
        return try await URLSession.shared.data(for: r).0
    }

    func paired() async throws -> (HTTPGatewayClient, Credentials) {
        _ = try await admin("admin/reset") // Go 网关没有，回 404，不影响
        // mode=lan：Go 网关同时接了 edge 时默认给密封链接；这组用例测的是明文接口。mock 忽略查询串。
        let link = try JSONDecoder().decode(AdminPair.self, from: try await admin("admin/pair?mode=lan")).link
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
        let mock = await Self.isPythonMock()
        let (client, _) = try await paired()
        let cfg = try await client.config()
        if mock {
            #expect(cfg.sip?.transport == "tls")
        } else {
            // 真实网关没有 sip 块，改为 media（transport.md 6.5）。
            #expect(cfg.sip == nil)
            #expect(cfg.media?.codecs == ["pcmu"] && cfg.media?.ptime == 20)
        }
        let status = try await client.status()
        #expect(status.modem.online)

        // 删会话要用的对端：mock 的种子里有，Go 网关上先发一条。
        let victim = "+8613912345678"
        if !mock {
            _ = try await client.sendMessage(to: victim, body: "删除之前的消息", clientID: "it-0-\(run)")
        }

        // 全量同步，种子里每条都要能解出来（不应出现 unknown）。
        var cursor = SyncPage.initialCursor
        var events: [SequencedEvent] = []
        while true {
            let page = try await client.sync(since: cursor, limit: 7)
            events += page.events
            cursor = page.next
            if !page.hasMore { break }
        }
        if mock { #expect(events.count > 20) }
        #expect(!events.contains { if case .unknown = $0.event { true } else { false } })
        // 游标是 "<epoch>:<seq>"；app 只当不透明字符串用，这里只是确认 mock 真的带了 epoch。
        #expect(cursor.contains(":"))

        // 幂等发送。
        let a = try await client.sendMessage(to: "10086", body: "CXYE", clientID: "it-1-\(run)")
        let b = try await client.sendMessage(to: "10086", body: "CXYE", clientID: "it-1-\(run)")
        #expect(a.id == b.id)

        try await client.markThreadRead(peer: "+8613800138000", upToTimestamp: Date().millisecondsSince1970)

        // 删会话带界限：只删到本地见过的最后一条，之后新发的保留。
        let seen = events.compactMap { e -> Int64? in
            if case .messageUpsert(let m) = e.event, m.peer == victim { m.timestamp } else { nil }
        }
        let upTo = try #require(seen.max())
        let fresh = try await client.sendMessage(to: victim, body: "删除之后的新消息", clientID: "it-2-\(run)")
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
        try await client.updateDevice(DeviceInfo(name: "it", voipToken: "abcdef0123456789"))
        // 以下用 mock 专有的 /admin/reset 和 /mock/sip/*。
        guard mock else { return }
        // 重置后 epoch 变了：旧游标即使 seq 不超前也失效，不会静默漏事件。
        _ = try await admin("admin/reset")
        await #expect(throws: GatewayError.cursorExpired) {
            _ = try await client.sync(since: "\(epoch):1", limit: 10)
        }
        // 紧急号码默认照常拨出（只有 --block-emergency 时才 403），app 不依赖服务端拒绝。
        let emergencyID = UUID().uuidString.lowercased()
        _ = try await client.mockDial(to: "+86 110", callID: emergencyID)
        try await client.mockHangup(callID: emergencyID)
    }

    /// 隐藏号码会话（peer 为空串）也能标已读、删会话。
    @Test func hiddenPeerThreadOperations() async throws {
        let (client, _) = try await paired()
        let body = "无主叫短信 \(run)"
        _ = try await admin("admin/sms", #"{"from":"anonymous","body":"\#(body)"}"#)
        // Go 网关的 admin/sms 只是把短信交给模拟模块，入库是异步的：轮询到这条出现为止（Python mock 是同步写入的）。
        var cursor = SyncPage.initialCursor
        var hidden: [Message] = []
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            var page: SyncPage
            repeat {
                page = try await client.sync(since: cursor, limit: 500)
                cursor = page.next
                hidden += page.events.compactMap { e -> Message? in
                    if case .messageUpsert(let m) = e.event, m.peer.isEmpty { m } else { nil }
                }
            } while page.hasMore
            if hidden.contains(where: { $0.body == body }) || ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(hidden.contains { $0.body == body }, "5 秒内没同步到这条无主叫短信")
        let upTo = try #require(hidden.map(\.timestamp).max())
        try await client.markThreadRead(peer: "", upToTimestamp: upTo)
        try await client.deleteThread(peer: "", upToTimestamp: upTo)
        let tail = try await client.sync(since: cursor, limit: 500)
        #expect(tail.events.contains { $0.event == .threadRead(peer: "", upToTimestamp: upTo) })
        #expect(tail.events.contains { $0.event == .threadDelete(peer: "", upToTimestamp: upTo) })
    }

    /// 号码规范化、收件号码校验、紧急号码判定与 app 一致。
    @Test func numberRules() async throws {
        let mock = await Self.isPythonMock()
        let (client, _) = try await paired()
        #expect(try await client.sendMessage(to: "0065 9123 4567", body: "hi", clientID: "n-1-\(run)").peer == "+6591234567")
        #expect(try await client.sendMessage(to: "+86 (0)10 6234 5678", body: "hi", clientID: "n-2-\(run)").peer == "+861062345678")
        #expect(try await client.sendMessage(to: "１３８００１３８０００", body: "hi", clientID: "n-3-\(run)").peer == "+8613800138000")
        for bad in ["Apple", "abc!!", "12"] {
            do {
                _ = try await client.sendMessage(to: bad, body: "x", clientID: "bad-\(bad)-\(run)")
                Issue.record("\(bad) 应该被拒绝")
            } catch GatewayError.server(let status, let code, _) {
                // message 只供日志（api.md 1.4），两边写法不同，不比较。
                #expect(status == 400 && code == "bad_request")
            }
        }
        // 紧急号码的通话部分走 mock 专有的 /mock/sip/*；真实网关的通话通道见 SimlinkInteropTests。
        guard mock else { return }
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
    @Test(Self.mockOnly) func unreadableModemFields() async throws {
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

    @Test(Self.mockOnly) func incomingCallFlow() async throws {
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
    @Test(Self.mockOnly) func readyAfterReconnectReinvites() async throws {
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

    /// 推送记录与发往 APNs 的请求（docs/api.md 第 5 节）。要验请求细节，mock 得用 `--apns-dry-run` 加一把临时测试密钥启动；
    /// 没配 APNs 时只验记录；真发（live）时跳过，免得把假 token 发给 Apple。
    @Test(Self.mockOnly) func pushDeliveries() async throws {
        let (client, creds) = try await paired()
        let mode = try await pushLog().apns
        guard mode != "live" else { return }

        let voip = String(repeating: "ab", count: 32), apns = String(repeating: "cd", count: 32)
        try await client.updateDevice(DeviceInfo(
            apnsToken: apns, voipToken: voip, pushEnvironment: .sandbox, bundleID: "com.example.simlink"))

        // 新短信：alert 里只有占位文案，thread-id 是 HMAC(push_key, peer) 的前 16 位，不带明文号码和正文。
        _ = try await admin("admin/sms", #"{"from":"95588","body":"验证码 482913"}"#)
        let sms = try #require(try await pushes().last { ($0["payload"] as? [String: Any])?["type"] as? String == "sms" })
        let smsDelivery = try delivery(sms, for: creds)
        let key = SymmetricKey(data: try #require(Data(base64Encoded: creds.pushKey)))
        let threadID = HMAC<SHA256>.authenticationCode(for: Data("95588".utf8), using: key)
            .map { String(format: "%02x", $0) }.joined().prefix(16)

        // 来电：VoIP 推送，带 collapse-id，不排队。
        let call = try JSONSerialization.jsonObject(
            with: try await admin("admin/call", #"{"from":"+8613800138000","ring_seconds":30}"#)) as? [String: Any]
        let callID = try #require(call?["id"] as? String)
        let voipEntry = try #require(try await pushes().last {
            ($0["payload"] as? [String: Any])?["call_id"] as? String == callID && $0["kind"] as? String == "voip"
        })
        let voipDelivery = try delivery(voipEntry, for: creds)
        try await client.hangUpCall(id: callID)

        guard mode == "dry-run" else {
            #expect(smsDelivery["status"] as? String == "off")
            #expect(voipDelivery["status"] as? String == "off")
            return
        }
        let smsRequest = try #require(smsDelivery["request"] as? [String: Any])
        let smsHeaders = try #require(smsRequest["headers"] as? [String: String])
        #expect(smsHeaders["apns-push-type"] == "alert")
        #expect(smsHeaders["apns-topic"] == "com.example.simlink")
        #expect(smsHeaders["apns-priority"] == "10")
        #expect(smsHeaders["authorization"] == "bearer <JWT 已隐藏>")
        #expect((smsRequest["url"] as? String)?.hasPrefix("https://api.sandbox.push.apple.com/3/device/cdcd") == true)
        let smsPayload = try #require(smsRequest["payload"] as? [String: Any])
        let aps = try #require(smsPayload["aps"] as? [String: Any])
        #expect((aps["alert"] as? [String: String])?["body"] == "新短信")
        #expect(aps["thread-id"] as? String == String(threadID))
        let smsJSON = String(decoding: try JSONSerialization.data(withJSONObject: smsPayload), as: UTF8.self)
        #expect(!smsJSON.contains("95588") && !smsJSON.contains("482913"))
        // 发件人和正文加密在 enc 里（5.4）：用配对时拿到的 push_key 解得开，排版后和扩展显示的一样。
        let content = try #require(PushNotificationContent.make(userInfo: smsPayload as [AnyHashable: Any], key: key) { _ in nil })
        #expect(content.title == "95588" && content.subtitle == "验证码 482913" && content.body == "验证码 482913")
        #expect(content.threadIdentifier == aps["thread-id"] as? String)

        let voipRequest = try #require(voipDelivery["request"] as? [String: Any])
        let voipHeaders = try #require(voipRequest["headers"] as? [String: String])
        #expect(voipHeaders["apns-push-type"] == "voip")
        #expect(voipHeaders["apns-topic"] == "com.example.simlink.voip")
        #expect(voipHeaders["apns-priority"] == "10")
        #expect(voipHeaders["apns-expiration"] == "0")
        #expect(voipHeaders["apns-collapse-id"] == callID)
        let jwt = try #require(voipDelivery["jwt"] as? [String: Any])
        #expect(jwt["segments"] as? Int == 3)
        #expect((jwt["header"] as? [String: String])?["alg"] == "ES256")
        #expect((jwt["header"] as? [String: String])?["kid"]?.isEmpty == false)
        #expect((jwt["claims"] as? [String: Any])?["iat"] is Int)
        #expect(jwt["signature_bytes"] as? Int == 64)

        // dry-run 里以 dead 结尾的 token 模拟 410 Unregistered：从设备记录里清掉，下一条就跳过。
        try await client.updateDevice(DeviceInfo(voipToken: String(repeating: "ab", count: 30) + "dead"))
        let test = try JSONSerialization.jsonObject(with: try await admin("admin/push-test", #"{"kinds":["voip"]}"#))
        let gone = try delivery(try #require(((test as? [String: Any])?["pushes"] as? [[String: Any]])?.first), for: creds)
        #expect(gone["http"] as? Int == 410 && gone["token_removed"] as? Bool == true)
        let again = try JSONSerialization.jsonObject(with: try await admin("admin/push-test", #"{"kinds":["voip"]}"#))
        let skipped = try delivery(try #require(((again as? [String: Any])?["pushes"] as? [[String: Any]])?.first), for: creds)
        #expect(skipped["status"] as? String == "skipped")
    }

    /// `?settle=1`：mock 等正在发的推送都有了结果再返回，这边不用轮询。
    func pushLog() async throws -> (apns: String, pushes: [[String: Any]]) {
        let obj = try JSONSerialization.jsonObject(with: try await admin("admin/pushes?settle=1")) as? [String: Any]
        return (obj?["apns"] as? String ?? "", obj?["pushes"] as? [[String: Any]] ?? [])
    }

    func pushes() async throws -> [[String: Any]] {
        try await pushLog().pushes
    }

    /// 一条推送记录里发给这台设备的那一份（mock 里可能还有前面用例配对的设备）。
    func delivery(_ entry: [String: Any], for creds: Credentials) throws -> [String: Any] {
        try #require((entry["deliveries"] as? [[String: Any]])?.first { $0["device_id"] as? String == creds.deviceID })
    }

    @Test(Self.mockOnly) func outgoingCallFlow() async throws {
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
