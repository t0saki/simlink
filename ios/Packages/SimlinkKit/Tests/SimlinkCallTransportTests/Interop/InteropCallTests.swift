import Foundation
import Testing
@testable import SimlinkCallTransport
import SimlinkCalls
@testable import SimlinkCore
import SimlinkMedia

/// 通话联调：真的 Go 网关（模拟模块，回声模式）+ 真的中转，app 侧是 `CallManager` + `GatewayCallTransport`
/// （`NWCallSocket`、密封模式下 Noise）+ 回环引擎。每个用例密封、明文各跑一遍。
///
/// 默认跳过；`scripts/interop.sh` 起好服务、导出环境变量后再跑（见 SimlinkInteropTests）。
/// 模拟模块的去电按号码尾数：`…0000` 振铃后忙，`…0001` 一直不接，其余振铃后接通。
@MainActor
@Suite("InteropCalls", .serialized, .enabled(if: Interop.isEnabled), .timeLimit(.minutes(2)))
struct InteropCallTests {
    init() {
        AppLanguage.pin(.simplifiedChinese)
    }

    // MARK: - 去电

    @Test("去电：dialing → remoteRinging → connected；回声约 1 秒往返；DTMF；本机挂断，记录 answered", arguments: Interop.Mode.allCases)
    func outgoingAnswered(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let rig = try await CallRig.make(mode)
            defer { rig.close() }
            let session = try rig.manager.startOutgoing(to: "+8613912345678")
            #expect(session.phase == .dialing)
            rig.ui.send(.audioSessionActivated)
            await rig.waitPhase("对方振铃") { $0 == .remoteRinging || $0 == .active }
            await rig.waitPhase("接通") { $0 == .active }
            #expect(rig.ui.connected == [session.id])

            try await Self.expectEcho(rig)

            #expect(rig.manager.sendDTMF("12#"))
            #expect(rig.manager.sendDTMF("*0"))
            await Interop.eventually("模块收到 DTMF") { (try? await Interop.simState().dtmf.hasSuffix("12#*0")) ?? false }

            rig.manager.hangUp()
            #expect(rig.phase == .ended(.localHangUp))
            let record = try await rig.finalRecord(session.id)
            #expect(record?.result == .answered && record?.direction == .outgoing && record?.answerTimestamp != nil)
            #expect(try await rig.syncedRecord(session.id)?.result == .answered)
            // 通道正常结束：app 关这条连接用 1000，没有重连。
            await Interop.eventually("通道收尾") { rig.transport.link(for: session.id) == nil }
            #expect(rig.sockets.sockets.count == 1)
            Self.expectFraming(try #require(rig.sockets.sockets.first), sealed: mode == .sealed)
        }
    }

    @Test("去电对方忙（…0000）", arguments: Interop.Mode.allCases)
    func outgoingBusy(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let rig = try await CallRig.make(mode)
            defer { rig.close() }
            let session = try rig.manager.startOutgoing(to: "13800000000")
            await rig.waitPhase("对方忙") { $0 == .ended(.remoteBusy) }
            #expect(try await rig.finalRecord(session.id)?.result == .busy)
        }
    }

    @Test("去电对方不接（…0001），接通前本机挂断：记录 cancelled", arguments: Interop.Mode.allCases)
    func outgoingCancelled(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let rig = try await CallRig.make(mode)
            defer { rig.close() }
            let session = try rig.manager.startOutgoing(to: "13800000001")
            rig.ui.send(.audioSessionActivated)
            await rig.waitPhase("对方振铃") { $0 == .remoteRinging }
            // 回铃音（450 Hz）从 dialing 起就转发（transport.md 6.3）。
            await Interop.eventually("收到回铃音") { (rig.engine?.snapshot.nonSilentFarFrames ?? 0) > 5 }
            rig.manager.hangUp()
            #expect(rig.phase == .ended(.cancelled))
            #expect(try await rig.finalRecord(session.id)?.result == .cancelled)
        }
    }

    @Test("模块离线时 dial：通道上 error modem_offline，按失败结束，不建通话记录", arguments: Interop.Mode.allCases)
    func dialRefusedModemOffline(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let rig = try await CallRig.make(mode)
            defer { rig.close() }
            try #require(try await Interop.admin("POST", "/admin/modem", json: ["online": false]).status == 200)
            let session = try rig.manager.startOutgoing(to: "+8613912345678")
            let offline = TransportEndCause.callChannel(errorCode: "modem_offline")
            guard case .failed(let text) = offline else { return }
            await rig.waitPhase("按模块离线结束") { $0 == .ended(.failed(text)) }
            try #require(try await Interop.admin("POST", "/admin/modem", json: ["online": true, "ims_registered": true]).status == 200)
            await #expect(throws: GatewayError.server(status: 404, code: "not_found", message: "")) {
                do {
                    _ = try await rig.client.call(id: session.id)
                } catch GatewayError.server(let status, let code, _) {
                    throw GatewayError.server(status: status, code: code, message: "")
                }
            }
        }
    }

    // MARK: - 来电

    @Test("来电：事件流 call → 振铃 → 接听 → 接通 → 回声 → 对方挂断，记录 answered", arguments: Interop.Mode.allCases)
    func incomingAnswered(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let rig = try await CallRig.make(mode)
            defer { rig.close() }
            let id = try await Interop.ringIncoming(ringSeconds: 30)
            await rig.waitPhase("来电振铃") { $0 == .incomingRinging }
            #expect(rig.manager.current?.id == id)
            #expect(rig.manager.current?.peer == Interop.number)

            rig.manager.answer()
            await Interop.eventually("answer 已发出") { rig.ui.answerSent == [id] }
            rig.ui.send(.audioSessionActivated)
            await rig.waitPhase("接通") { $0 == .active }
            try await Self.expectEcho(rig)

            try await Interop.remoteHangUp(id)
            await rig.waitPhase("对方挂断") { $0 == .ended(.remoteHangUp) }
            #expect(try await rig.finalRecord(id)?.result == .answered)
        }
    }

    @Test("来电对方在接听前放弃：未接；推送记录里有这台设备的 VoIP 推送和未接来电通知", arguments: Interop.Mode.allCases)
    func incomingMissed(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let rig = try await CallRig.make(mode)
            defer { rig.close() }
            let id = try await Interop.ringIncoming(ringSeconds: 2)
            await rig.waitPhase("来电振铃") { $0 == .incomingRinging }
            await rig.waitPhase("未接", timeout: .seconds(10)) { $0 == .ended(.missed) }
            let record = try await rig.finalRecord(id)
            #expect(record?.result == .missed && record?.isSeen == false)

            var mine: [[String: Any]] = []
            await Interop.eventually("推送记录") {
                mine = ((try? await Interop.pushes()) ?? []).filter {
                    $0["device_id"] as? String == rig.credentials.deviceID && $0["ref"] as? String == id
                }
                return mine.count >= 2
            }
            #expect(mine.contains { $0["kind"] as? String == "voip" && $0["type"] as? String == "call" })
            #expect(mine.contains { $0["kind"] as? String == "alert" && $0["type"] as? String == "call_missed" })
            #expect(mine.allSatisfy { $0["outcome"] as? String == "dry-run" }, "\(mine)")
            #expect(mine.filter { $0["kind"] as? String == "voip" }.count == 1, "每通每台设备最多一次 VoIP 推送")
        }
    }

    @Test("来电拒接：通道上 hangup decline，记录 rejected", arguments: Interop.Mode.allCases)
    func incomingDeclined(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let rig = try await CallRig.make(mode)
            defer { rig.close() }
            let id = try await Interop.ringIncoming(ringSeconds: 30)
            await rig.waitPhase("来电振铃") { $0 == .incomingRinging }
            // 等通道对上（attach 得到 ringing），拒接走通道而不是 HTTP 兜底。
            await Interop.eventually("通话通道已连") { !rig.sockets.sockets.isEmpty }
            try await Task.sleep(for: .milliseconds(500))
            rig.manager.decline()
            #expect(rig.phase == .ended(.declined))
            #expect(try await rig.finalRecord(id)?.result == .rejected)
        }
    }

    // MARK: - 断线接回

    @Test("通话中通道断了（app 以 1001 关掉旧连接）：宽限期内重连 attach 接回，通话不断、声音继续", arguments: Interop.Mode.allCases)
    func midCallDropReattach(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let rig = try await CallRig.make(mode)
            defer { rig.close() }
            let session = try rig.manager.startOutgoing(to: "+8613912345678")
            rig.ui.send(.audioSessionActivated)
            await rig.waitPhase("接通") { $0 == .active }
            try await Self.expectEcho(rig)

            let first = try #require(rig.sockets.sockets.first)
            first.kill()
            await Interop.eventually("重连") { rig.sockets.sockets.count >= 2 }
            #expect(first.closeCodes == [1001], "断线后 app 用 1001 关旧连接，再重连")
            // 网关不能把 1001 当成挂断（transport.md 6.4）：通话还在，接回后声音继续。
            let before = rig.engine?.snapshot.echoFrames ?? 0
            await Interop.eventually("接回后回声继续", timeout: .seconds(5)) {
                (rig.engine?.snapshot.echoFrames ?? 0) > before + 25
            }
            #expect(rig.phase == .active)
            #expect(try await rig.client.call(id: session.id).result == nil)

            try await Interop.remoteHangUp(session.id)
            await rig.waitPhase("对方挂断") { $0 == .ended(.remoteHangUp) }
            #expect(try await rig.finalRecord(session.id)?.result == .answered)
        }
    }

    // MARK: - 凭据失效

    @Test("设备已解除配对：通道连不上，transport 经 HTTP 核实是 401 → 这通立刻按需要重新配对结束，不白等 10 秒宽限期",
          arguments: Interop.Mode.allCases)
    func revokedDeviceCannotCall(mode: Interop.Mode) async throws {
        try await Interop.exclusively {
            let rig = try await CallRig.make(mode)
            defer { rig.close() }
            try await rig.client.unpair()
            let started = ContinuousClock.now
            _ = try rig.manager.startOutgoing(to: "+8613912345678")
            guard case .failed(let text) = TransportEndCause.callChannelUnauthorized() else { return }
            await rig.waitPhase("按凭据失效结束", timeout: .seconds(8)) { $0 == .ended(.failed(text)) }
            #expect(ContinuousClock.now - started < .seconds(5))
            await #expect(throws: GatewayError.unauthorized) { try await rig.transport.register() }
        }
    }

    // MARK: - 小工具

    /// 两个方向的帧格式（transport.md 4.3、6.1、6.6）：控制消息是 `0x01 ‖ 填充到档位的密封帧`（短消息 257 字节），
    /// 音频是 `0x02 ‖ seq(4) ‖ 160 字节`、不填充；密封模式下每条再加 16 字节 tag，第一条是 96 字节的握手消息 1、
    /// 收到的第一条是 48 字节的握手消息 2。
    static func expectFraming(_ socket: KillableSocket, sealed: Bool) {
        let tiers = [256, 1024, 4096, 16384, 65536]
        var wire = socket.wire
        if sealed {
            #expect(wire.first { $0.sent }?.count == 96, "握手消息 1")
            #expect(wire.first { !$0.sent }?.count == 48, "握手消息 2")
            wire.removeAll { $0.count == 96 || $0.count == 48 }
            // 密文看不到类型字节，只能按长度：控制 1 + 档位 + 16，音频 165 + 16。
            for w in wire {
                #expect(w.count == 165 + 16 || tiers.contains(w.count - 1 - 16), "密封消息长度 \(w)")
            }
            #expect(wire.contains { $0.sent && $0.count == 181 } && wire.contains { !$0.sent && $0.count == 181 })
            #expect(wire.contains { $0.sent && $0.count == 273 } && wire.contains { !$0.sent && $0.count == 273 })
        } else {
            for w in wire {
                switch w.first {
                case 0x01: #expect(tiers.contains(w.count - 1), "控制消息 \(w)")
                case 0x02: #expect(w.count == 165, "音频 \(w)")
                default: Issue.record("不认识的类型字节 \(w)")
                }
            }
            #expect(wire.first?.sent == true && wire.first?.first == 0x01 && wire.first?.count == 257, "第一条是 dial")
            #expect(wire.contains { !$0.sent && $0.first == 0x01 } && wire.contains { !$0.sent && $0.first == 0x02 })
        }
    }

    /// 上行的音经模拟模块回声约 1 秒后原样回到下行（非静音的下行帧送进了引擎）。
    /// 回声延迟从切换音调的时刻量起，所以 `switchTone()` 只能调一次：每通电话量一次。
    static func expectEcho(_ rig: CallRig) async throws {
        await Interop.eventually("收到自己的回声", timeout: .seconds(5)) {
            (rig.engine?.snapshot.echoFrames ?? 0) >= 25
        }
        let engine = try #require(rig.engine)
        let switched = engine.switchTone()
        await Interop.eventually("切换后的音调回来", timeout: .seconds(5)) {
            engine.snapshot.firstSwitchedEchoAt != nil
        }
        let s = engine.snapshot
        #expect(s.toneFramesSent > 0 && s.nonSilentFarFrames > 0)
        if let back = s.firstSwitchedEchoAt {
            let delay = back - switched
            #expect(delay > .milliseconds(900) && delay < .milliseconds(2000), "回声往返 \(delay)")
        }
    }
}
