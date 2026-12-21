import Foundation
import Testing
@testable import SimlinkCore
import SimlinkStore

/// 真的 Go 网关（模拟模块）+ 真的中转，走 app 的真实代码：`Pairing`、`HTTPGatewayClient`（密封模式下经 `x` 通道）、
/// `GatewayEventStream`（密封模式下是 `SealedEventStreamTransport`）、`SyncEngine`。每个用例密封、明文各跑一遍。
///
/// 默认跳过；`scripts/interop.sh` 起好网关和中转、导出环境变量后再跑：
///
///     scripts/interop.sh                       # 编译、起服务、跑全部 Interop 用例、收尾
///     scripts/interop.sh --keep --no-tests     # 只起服务；另开终端按它打印的变量手动跑
@Suite("InteropAPI", .serialized, .enabled(if: Interop.isEnabled), .timeLimit(.minutes(2)))
struct InteropAPITests {
    /// 每次运行不同：网关不会被重置，固定的 client_id、正文会撞上之前运行留下的数据。
    let run = UUID().uuidString.prefix(8).lowercased()

    // MARK: - 配对、配置、状态、设备、全量同步

    @Test("配对 → config / status 解码 → 上报设备 → 从 0 同步", arguments: Interop.Mode.allCases)
    func pairAndBasics(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let link = try PairingLink(string: try await Interop.scriptLinkOrFresh(mode))
            #expect(link.isSealed == (mode == .sealed))
            let creds = try await Pairing.pair(link: link, deviceName: "interop \(mode)")
            #expect(creds.isSealed == (mode == .sealed))
            #expect(creds.deviceID.hasPrefix("d_"))
            #expect(Data(base64Encoded: creds.pushKey)?.count == 32)

            // 配对码只能用一次。
            do {
                _ = try await Pairing.pair(link: link, deviceName: "again")
                Issue.record("同一个配对码第二次配对应该失败")
            } catch GatewayError.server(let status, let code, _) {
                #expect(status == 400 && code == "bad_code")
            }

            let client = HTTPGatewayClient(credentials: creds)
            let config = try await client.config()
            #expect(config.sip == nil)
            #expect(config.media == GatewayConfig.Media(codecs: ["pcmu"], ptime: 20))
            #expect(config.limits.smsMaxChars == 1000)
            // 线上的原始 JSON：没有 sip 块，有 media 块（transport.md 6.5）。经同一条传输（密封时是 x 通道）取。
            let raw = try await HTTPTransport(credentials: creds, session: .simlinkDefault, timeout: 15)
                .send("GET", ["v1", "config"])
            let object = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
            #expect(object["sip"] == nil)
            #expect(object["media"] != nil)

            let before = Date().millisecondsSince1970
            let status = try await client.status()
            #expect(status.modem.online)
            #expect(status.modem.imsRegistered)
            #expect(abs(status.serverTimestamp - before) < 5_000)

            try await client.updateDevice(DeviceInfo(
                name: "interop \(mode)", apnsToken: String(repeating: "ab", count: 32),
                voipToken: String(repeating: "cd", count: 32), pushEnvironment: .sandbox,
                bundleID: "com.example.simlink", appVersion: "1.0 (1)", osVersion: "27.1", locale: "zh_CN"
            ))
            // 按字段合并：只带 name 不会清掉 token（api.md 2.3）。
            try await client.updateDevice(DeviceInfo(name: "interop \(mode) renamed"))

            let (events, cursor) = try await Interop.syncAll(client, from: SyncPage.initialCursor)
            #expect(cursor.contains(":"), "游标是 <epoch>:<seq>")
            #expect(!events.contains { if case .unknown = $0.event { true } else { false } })
            // 没有新变更：空页，游标不变。
            let empty = try await client.sync(since: cursor, limit: 10)
            #expect(empty.events.isEmpty && empty.next == cursor && !empty.hasMore)
            // 认不出的游标、seq 超前的游标都是 410。
            let epoch = try #require(cursor.split(separator: ":").first)
            for bad in ["nope", "\(epoch):99999999", "ffffffff:1"] {
                await #expect(throws: GatewayError.cursorExpired) { _ = try await client.sync(since: bad, limit: 10) }
            }
        }
    }

    // MARK: - 收短信：事件流提示 → 同步拿到

    @Test("注入短信 → 事件流 sync 提示 → 同步拿到（含倒序到达的长短信）", arguments: Interop.Mode.allCases)
    func incomingSMS(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let creds = try await Interop.pair(mode)
            let client = HTTPGatewayClient(credentials: creds)
            let stream = GatewayEventStream(credentials: creds, configuration: .interop)
            let recorder = EventRecorder(stream)
            stream.start()
            defer { stream.stop() }
            _ = await recorder.wait("connected") { $0 == .connected }
            var (_, cursor) = try await Interop.syncAll(client, from: SyncPage.initialCursor)

            for (body, reverse) in [
                ("联调短信 \(run)：周三上午的会改到下午三点。", false),
                (String(repeating: "长短信分段到达，网关按序号拼好再落库。", count: 8) + run, true),
            ] {
                let mark = recorder.count
                let parts = try await Interop.injectSMS(from: Interop.number, body: body, reverse: reverse)
                if reverse { #expect(parts >= 3, "长短信应该分成多段送进模块") }
                _ = await recorder.wait(after: mark, "sync 提示") { if case .syncHint = $0 { true } else { false } }
                let (events, next) = try await Interop.syncAll(client, from: cursor)
                cursor = next
                let messages = events.compactMap { e -> Message? in
                    if case .messageUpsert(let m) = e.event, m.body == body { m } else { nil }
                }
                let m = try #require(messages.last, "同步里没有这条短信")
                #expect(messages.count == 1)
                #expect(m.peer == Interop.number && m.direction == .incoming && m.status == .received)
                #expect(!m.isRead && m.clientID == nil)
            }
        }
    }

    // MARK: - 发短信：幂等、状态经同步到 sent

    @Test("发短信：client_id 幂等，状态经同步走到 sent，模块只发一次", arguments: Interop.Mode.allCases)
    func sendSMS(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let creds = try await Interop.pair(mode)
            let client = HTTPGatewayClient(credentials: creds)
            var (_, cursor) = try await Interop.syncAll(client, from: SyncPage.initialCursor)

            let clientID = UUID().uuidString.lowercased()
            let body = "联调发送 \(run)"
            let first = try await client.sendMessage(to: "138 0013 8000", body: body, clientID: clientID)
            #expect(first.peer == Interop.number, "服务端负责规范化（api.md 1.3）")
            #expect(first.direction == .outgoing && first.clientID == clientID)
            #expect([.queued, .sending, .sent].contains(first.status))
            // 同一个 client_id 再提交：不管 to/body，都返回原来那条，不再发送。
            let again = try await client.sendMessage(to: "10086", body: "别的内容", clientID: clientID)
            #expect(again.id == first.id && again.body == body && again.peer == Interop.number)

            var final: Message?
            try await Interop.eventually("同步里这条变成 sent") {
                let (events, next) = try await Interop.syncAll(client, from: cursor)
                cursor = next
                for case .messageUpsert(let m) in events.map(\.event) where m.id == first.id {
                    #expect(m.clientID == clientID, "每条 message.upsert 都要带回 client_id")
                    final = m
                }
                return final?.status == .sent
            }
            #expect(try await Interop.simState().sent.filter { $0.text == body }.count == 1)

            // 号码不合法、太长：400。
            do {
                _ = try await client.sendMessage(to: "Apple", body: "x", clientID: UUID().uuidString.lowercased())
                Issue.record("字母收件人应该被拒绝")
            } catch GatewayError.server(let status, let code, _) {
                #expect(status == 400 && code == "bad_request")
            }
            do {
                _ = try await client.sendMessage(
                    to: Interop.number, body: String(repeating: "长", count: 1001), clientID: UUID().uuidString.lowercased())
                Issue.record("超长短信应该被拒绝")
            } catch GatewayError.server(let status, let code, _) {
                #expect(status == 400 && code == "too_long")
            }
        }
    }

    // MARK: - 会话操作（查询串经密封信封原样过去）

    @Test("标已读、删会话（peer 带 + 号，放在查询串里）、删消息、标已看：同步里出现对应事件", arguments: Interop.Mode.allCases)
    func threadOperations(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let creds = try await Interop.pair(mode)
            let client = HTTPGatewayClient(credentials: creds)
            let peer = "+8613912345678"
            let sent = try await client.sendMessage(to: peer, body: "会话操作 \(run)", clientID: UUID().uuidString.lowercased())
            let (_, cursor) = try await Interop.syncAll(client, from: SyncPage.initialCursor)

            try await client.markThreadRead(peer: peer, upToTimestamp: sent.timestamp)
            try await client.deleteThread(peer: peer, upToTimestamp: sent.timestamp)
            try await client.deleteThread(peer: "", upToTimestamp: sent.timestamp)
            try await client.deleteMessage(id: "m_does_not_exist")
            try await client.markCallsSeen(upToTimestamp: Date().millisecondsSince1970)
            await #expect(throws: GatewayError.server(status: 404, code: "not_found", message: "")) {
                do {
                    _ = try await client.call(id: UUID().uuidString.lowercased())
                } catch GatewayError.server(let status, let code, _) {
                    throw GatewayError.server(status: status, code: code, message: "")
                }
            }

            let (events, _) = try await Interop.syncAll(client, from: cursor)
            let kinds = events.map(\.event)
            #expect(kinds.contains(.threadRead(peer: peer, upToTimestamp: sent.timestamp)))
            #expect(kinds.contains(.threadDelete(peer: peer, upToTimestamp: sent.timestamp)))
            #expect(kinds.contains(.threadDelete(peer: "", upToTimestamp: sent.timestamp)))
        }
    }

    // MARK: - 模块离线

    @Test("模块离线：事件流 status 事件解得出来；发短信 503 modem_offline；恢复后 online", arguments: Interop.Mode.allCases)
    func modemOffline(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let creds = try await Interop.pair(mode)
            let client = HTTPGatewayClient(credentials: creds)
            let stream = GatewayEventStream(credentials: creds, configuration: .interop)
            let recorder = EventRecorder(stream)
            stream.start()
            defer { stream.stop() }
            _ = await recorder.wait("connected") { $0 == .connected }

            let mark = recorder.count
            try #require(try await Interop.admin("POST", "/admin/modem", json: ["online": false]).status == 200)
            defer { Task { _ = try? await Interop.admin("POST", "/admin/modem", json: ["online": true, "ims_registered": true]) } }
            _ = await recorder.wait(after: mark, "status 事件：离线") { if case .modem(let m) = $0 { !m.online } else { false } }
            #expect(try await client.status().modem.online == false)
            await #expect(throws: GatewayError.modemOffline) {
                _ = try await client.sendMessage(to: Interop.number, body: "离线时发", clientID: UUID().uuidString.lowercased())
            }

            let back = recorder.count
            try #require(try await Interop.admin("POST", "/admin/modem", json: ["online": true, "ims_registered": true]).status == 200)
            // 模拟模块离线时 VoLTE 也掉了，恢复时一起恢复（真模块要重新注册 IMS）。
            _ = await recorder.wait(after: back, "status 事件：恢复") {
                if case .modem(let m) = $0 { m.online && m.imsRegistered } else { false }
            }
            let status = try await client.status()
            #expect(status.modem.online && status.modem.imsRegistered)
        }
    }

    // MARK: - 并发共享会话；网关重启后透明重新握手

    @Test("16 个并发请求共用一条会话；网关重启后请求照常（密封模式下透明重新握手），事件流自己连回来",
          .enabled(if: Interop.hasControl), arguments: Interop.Mode.allCases)
    func concurrencyAndRestart(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let creds = try await Interop.pair(mode)
            let client = HTTPGatewayClient(credentials: creds)
            _ = try await client.status()
            let sessionsBefore = try await Interop.gatewayStatus()["sealed_sessions"] as? Int

            try await Self.concurrently(16) { _ = try await client.status() }
            let sessionsAfter = try await Interop.gatewayStatus()["sealed_sessions"] as? Int
            #expect(sessionsAfter == sessionsBefore, "16 个并发请求不应该各自握手")

            let stream = GatewayEventStream(credentials: creds, configuration: .interop)
            let recorder = EventRecorder(stream)
            stream.start()
            defer { stream.stop() }
            _ = await recorder.wait("connected") { $0 == .connected }

            let mark = recorder.count
            try await Interop.control("restart-gateway")
            _ = await recorder.wait(after: mark, "重启时断开") { $0 == .disconnected }

            // 网关重启后旧会话全部作废：第一个请求收到"会话未知"，重新握手后重发，调用方看不到错误。
            try await Self.concurrently(16) { _ = try await client.config() }
            if mode == .sealed {
                #expect(try await Interop.gatewayStatus()["sealed_sessions"] as? Int == 1,
                        "重启后 16 个并发请求只应握手一次")
            }

            _ = await recorder.wait(after: mark, timeout: .seconds(15), "重启后事件流重连") { $0 == .connected }
            let hint = recorder.count
            try await Interop.injectSMS(from: Interop.number, body: "重启之后 \(run)")
            _ = await recorder.wait(after: hint, "重启后的 sync 提示") { if case .syncHint = $0 { true } else { false } }
        }
    }

    // MARK: - 中转自己的错误

    @Test("经中转：网关收下请求不应答就关流 → edge 回 503（不带 X-Relay）；网关停了 → 503 X-Relay offline。都是可重试的传输层错误，恢复后照常",
          .enabled(if: Interop.hasControl))
    func relayErrorsAreRetryable() async throws {
        try await Interop.exclusively {
            let creds = try await Interop.pair(.sealed)
            let client = HTTPGatewayClient(credentials: creds)
            _ = try await client.status()

            // 类型字节不认识的 x 请求：网关不应答、直接关这条流，edge 回 503，不带 X-Relay（网关和 edge 之间还有别的连接）。
            let http = HTTPTransport(credentials: creds, session: .simlinkDefault, timeout: 15)
            do {
                _ = try await http.postRelay(.requests, body: Data([0x07]) + Data(count: 40), logPath: "/x interop")
                Issue.record("坏的 x 请求应该失败")
            } catch let error as GatewayError {
                guard case .transport(let text) = error else {
                    Issue.record("应是传输层错误：\(error)")
                    return
                }
                #expect(error.isRetryable)
                #expect(text.contains("503") && !text.contains("不在线"), "\(text)")
            }
            _ = try await client.status()

            try await Interop.control("stop-gateway")
            do {
                _ = try await client.status()
                Issue.record("网关停了，请求应该失败")
            } catch let error as GatewayError {
                guard case .transport(let text) = error else {
                    Issue.record("应是传输层错误：\(error)")
                    return
                }
                #expect(error.isRetryable)
                #expect(text.contains("不在线"), "X-Relay: offline：\(text)")
            }
            try await Interop.control("start-gateway")
            // 新进程不认识旧会话：透明地重新握手。
            #expect(try await client.status().modem.online)
        }
    }

    // MARK: - 解除配对

    @Test("解除配对之后请求是 401（密封模式下是密封响应里面的 401），事件流停下", arguments: Interop.Mode.allCases)
    func unpair(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let creds = try await Interop.pair(mode)
            let client = HTTPGatewayClient(credentials: creds)
            let stream = GatewayEventStream(credentials: creds, configuration: .interop)
            let recorder = EventRecorder(stream)
            stream.start()
            defer { stream.stop() }
            _ = await recorder.wait("connected") { $0 == .connected }

            try await client.unpair()
            await #expect(throws: GatewayError.unauthorized) { _ = try await client.status() }
            await #expect(throws: GatewayError.unauthorized) { _ = try await client.sync(since: "0", limit: 1) }
            _ = await recorder.wait("事件流断开") { $0 == .disconnected }
            if mode == .lan {
                // 明文事件流回 401：停止重连。
                await Interop.eventually("事件流进入 unauthorized") { stream.state == .unauthorized }
            } else {
                // 密封事件流不回 401（没登记的设备握手时通道直接被关，api.md 第 4 节），只会退避重连、连不上。
                try await Task.sleep(for: .seconds(1))
                #expect(stream.state != .connected)
            }
            // 设备撤销后同一套密钥重新配对也行（新设备）。
            let again = try await Pairing.pair(link: try PairingLink(string: try await Interop.freshLink(mode)), deviceName: "again")
            #expect(again.deviceID != creds.deviceID)
            _ = try await HTTPGatewayClient(credentials: again).status()
        }
    }

    // MARK: - SyncEngine

    @Test("SyncEngine + 事件流：注入的短信落进本地库", arguments: Interop.Mode.allCases)
    func syncEngine(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let creds = try await Interop.pair(mode)
            let client = HTTPGatewayClient(credentials: creds)
            let stream = GatewayEventStream(credentials: creds, configuration: .interop)
            let db = try AppDatabase.inMemory()
            let engine = SyncEngine(client: client, events: stream, database: db)
            await engine.start()
            stream.start()
            defer { stream.stop() }
            await Interop.eventually("首次同步完成") {
                if case .idle(let last) = engine.state { last != nil } else { false }
            }
            let body = "同步引擎 \(run)"
            try await Interop.injectSMS(from: "95588", body: body)
            try await Interop.eventually("本地库里有这条") {
                try await db.messages(peer: "95588").contains { $0.body == body }
            }
            #expect(try await db.cursor().contains(":"))
            await engine.shutdown()
        }
    }

    // MARK: - 小工具

    static func concurrently(_ n: Int, _ body: @escaping @Sendable () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<n { group.addTask { try await body() } }
            try await group.waitForAll()
        }
    }
}
