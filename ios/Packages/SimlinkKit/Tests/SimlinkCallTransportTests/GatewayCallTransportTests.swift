import Foundation
import Testing
@testable import SimlinkCallTransport
@testable import SimlinkCore
import SimlinkCalls
import SimlinkMedia

/// `GatewayCallTransport` 对着脚本化的假 home（docs/transport.md 第 6 节）。
@MainActor
@Suite("通话通道")
struct GatewayCallTransportTests {
    init() {
        AppLanguage.pin(.simplifiedChinese)
    }

    typealias H = ChannelHarness

    // MARK: - 去电

    @Test("去电：dial → dialing → alerting → active → 对方挂断")
    func outgoingHappyPath() async throws {
        let h = ChannelHarness()
        let id = H.outgoingID
        let home = try await h.dialing(id)

        let dial = try #require(home.controls.first)
        #expect(dial["t"] as? String == "dial")
        #expect(dial["call_id"] as? String == id)
        #expect(dial["to"] as? String == H.number)
        #expect(dial["codecs"] as? [String] == ["pcmu"])

        home.state("dialing", callID: id)
        // 回铃音从 dialing 起就发（6.3）。
        home.sendAudio(seq: 0)
        home.state("alerting", callID: id)
        await h.waitForEvent(.remoteRinging(callID: id))
        home.state("active", callID: id)
        await h.waitForEvent(.connected(callID: id))
        home.sendAudio(seq: 1)
        h.drain(id)
        #expect(h.engine.stats.playout.receivedFrames == 2)

        home.state("ended", callID: id, result: "answered")
        await h.waitForEvent(.ended(callID: id, cause: .remoteHangUp))
        #expect(h.callEvents == [
            .remoteRinging(callID: id), .connected(callID: id), .ended(callID: id, cause: .remoteHangUp),
        ])
        #expect(home.socket.closeCode == 1000)
        await waitUntil("link 收尾") { h.link(id) == nil }
        #expect(!h.engine.isRunning)
    }

    @Test("dial 被拒（error）：按 code 映射，startCall 已经返回", arguments: [
        ("busy", TransportEndCause.failed("模块正在通话中")),
        ("modem_offline", .failed("模块不在线")),
        ("emergency_blocked", .failed("网关不允许拨打紧急号码")),
        ("bad_request", .failed("请求无效")),
    ])
    func dialRejected(code: String, expected: TransportEndCause) async throws {
        let h = ChannelHarness()
        let home = try await h.dialing()
        home.error(code)
        await h.waitForEvent(.ended(callID: H.outgoingID, cause: expected))
        #expect(home.socket.closeCode == 1000)
    }

    @Test("去电结束的 result 映射", arguments: [
        ("busy", TransportEndCause.busy),
        ("failed", .failed("对端返回失败")),
        ("cancelled", .remoteHangUp),
    ])
    func dialEndedResult(result: String, expected: TransportEndCause) async throws {
        let h = ChannelHarness()
        let home = try await h.dialing()
        home.state("dialing", callID: H.outgoingID)
        home.state("ended", callID: H.outgoingID, result: result)
        await h.waitForEvent(.ended(callID: H.outgoingID, cause: expected))
    }

    @Test("还没收到 state 就断了：重连后重发 dial（home 对重复的 call_id 当作 attach）")
    func dialResentBeforeFirstState() async throws {
        let h = ChannelHarness()
        let home = try await h.dialing()
        home.socket.drop()
        h.advance(by: .zero)
        let home2 = await h.home(1)
        try await home2.accept()
        #expect(home2.controls.first?["t"] as? String == "dial")
        home2.state("dialing", callID: H.outgoingID)
        h.drain(H.outgoingID)
        home2.socket.drop()
        h.advance(by: .zero)
        let home3 = await h.home(2)
        try await home3.accept()
        // 收到过 state 之后再接回就是 attach。
        #expect(home3.controls.first?["t"] as? String == "attach")
        #expect(home3.controls.first?["call_id"] as? String == H.outgoingID)
    }

    @Test("去电一直连不上：宽限期过后 startCall 抛错")
    func dialNeverConnects() async throws {
        let h = ChannelHarness()
        let transport = h.transport
        let start = Pending { try await transport.startCall(to: H.number, callID: H.outgoingID) }
        _ = await h.home(0)
        h.advance(by: .seconds(10))
        await #expect(throws: GatewayError.self) { try await start.value() }
        #expect(h.factory.sockets.count >= 2, "宽限期内应该重连过")
        #expect(h.factory.sockets.allSatisfy { $0.isClosed })
    }

    // MARK: - 来电

    @Test("来电：attach → ringing 报 incomingInvite → 接听发出后 answer 返回 → active 报 connected")
    func incomingHappyPath() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        let attach = try #require(home.controls.first)
        #expect(attach["t"] as? String == "attach")
        #expect(attach["call_id"] as? String == id)
        #expect(attach["codecs"] as? [String] == ["pcmu"])

        try await h.transport.answer(callID: id)
        // answer() 返回时 answer 已经在线路上了，home 还没报 active。
        #expect(home.controlTypes.contains("answer"))
        #expect(!h.callEvents.contains(.connected(callID: id)))

        home.state("active", callID: id)
        await h.waitForEvent(.connected(callID: id))
        #expect(h.callEvents == [.incomingInvite(callID: id), .connected(callID: id)])
    }

    @Test("attach 之前就点了接听：排队，通道对上（ringing）后立刻发 answer")
    func answerQueuedBeforeAttach() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        await h.transport.prepareIncoming(callID: id)
        let transport = h.transport
        let answering = Pending { try await transport.answer(callID: id) }
        let home = await h.home(0)
        try await home.accept()
        await h.settle()
        #expect(!home.controlTypes.contains("answer"), "ringing 之前不能发 answer")
        #expect(!answering.isDone)
        home.state("ringing", callID: id)
        try await answering.value()
        #expect(home.controlTypes == ["attach", "answer"])
        await h.waitForEvent(.incomingInvite(callID: id))
    }

    @Test("拒接：通道上发 hangup decline，不再上报结束，home 关闭后收尾")
    func decline() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.end(callID: id, reason: .declined)
        let hangup = try #require(home.controls.last)
        #expect(hangup["t"] as? String == "hangup")
        #expect(hangup["reason"] as? String == "decline")
        home.state("ended", callID: id, result: "rejected")
        await waitUntil("link 收尾") { h.link(id) == nil }
        await h.settle()
        #expect(h.callEvents == [.incomingInvite(callID: id)])
        #expect(h.fallback.rejectedIDs.isEmpty)
    }

    @Test("挂断后 home 一直不关：等 hangupLinger 后自己关")
    func hangupLinger() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.end(callID: id, reason: .normal)
        #expect(home.controls.last?["reason"] as? String == "normal")
        #expect(!home.socket.isClosed)
        h.advance(by: .seconds(1))
        #expect(home.socket.closeCode == 1000)
        await waitUntil("link 收尾") { h.link(id) == nil }
    }

    @Test("另一台设备接了：answered_elsewhere → completedElsewhere；挂着的接听失败")
    func answeredElsewhere() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        home.state("ended", callID: id, result: "answered_elsewhere")
        await h.waitForEvent(.ended(callID: id, cause: .completedElsewhere))
        await #expect(throws: GatewayError.server(status: 404, code: "not_found", message: "")) {
            try await h.transport.answer(callID: id)
        }
    }

    @Test("attach 的应答就是 ended / error：直接结束，不报 incomingInvite", arguments: [
        (#"{"t":"state","call_id":"\#(ChannelHarness.incomingID)","state":"ended","result":"missed"}"#, TransportEndCause.noAnswer),
        (#"{"t":"error","code":"not_found"}"#, .remoteHangUp),
        (#"{"t":"error","code":"call_ended"}"#, .remoteHangUp),
    ])
    func attachAnsweredEnded(reply: String, expected: TransportEndCause) async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        await h.transport.prepareIncoming(callID: id)
        let transport = h.transport
        let answering = Pending { try await transport.answer(callID: id) }
        let home = await h.home(0)
        try await home.accept()
        home.send(reply)
        await h.waitForEvent(.ended(callID: id, cause: expected))
        #expect(h.callEvents == [.ended(callID: id, cause: expected)])
        // 排着的接听拿到"这通没了"的错误（CallManager 据此按未接处理）。
        do {
            try await answering.value()
            Issue.record("接听应当失败")
        } catch let error as GatewayError {
            guard case .server(let status, _, _) = error else {
                Issue.record("错误应当是 server：\(error)")
                return
            }
            #expect(status == 409 || status == 404)
        }
        #expect(home.socket.closeCode == 1000)
    }

    @Test("prepareIncoming 重复调用只连一条通道")
    func prepareIsIdempotent() async throws {
        let h = ChannelHarness()
        await h.transport.prepareIncoming(callID: H.incomingID)
        await h.transport.prepareIncoming(callID: H.incomingID.uppercased())
        _ = await h.home(0)
        await h.settle()
        #expect(h.factory.sockets.count == 1)
    }

    @Test("不是这通的 state、不认识的控制消息：忽略，不断开")
    func ignoresForeignState() async throws {
        let h = ChannelHarness()
        await h.transport.prepareIncoming(callID: H.incomingID)
        let home = await h.home(0)
        try await home.accept()
        home.state("ringing", callID: "00000000-0000-0000-0000-000000000000")
        home.send(#"{"t":"future_thing","x":1}"#)
        home.send(#"{"no_type":true}"#)
        await h.settle()
        #expect(h.callEvents.isEmpty)
        #expect(!home.socket.isClosed)
        home.state("ringing", callID: H.incomingID)
        await h.waitForEvent(.incomingInvite(callID: H.incomingID))
    }

    // MARK: - 探活

    @Test("没有音频时每 5 秒 ping；15 秒收不到任何消息判死并重连")
    func pingAndLiveness() async throws {
        let h = ChannelHarness()
        let home = try await h.ringingIncoming()
        h.advance(by: .seconds(5))
        #expect(home.controls.last?["t"] as? String == "ping")
        #expect(home.controls.last?["n"] as? Int == 1)
        home.send(#"{"t":"pong","n":1}"#)

        h.advance(by: .seconds(5))
        #expect(home.controls.filter { $0["t"] as? String == "ping" }.count == 2)
        // 最后收到的是 t=5 的 pong：t=20 才判死。
        h.advance(by: .milliseconds(9_900))
        #expect(h.factory.sockets.count == 1)
        #expect(!home.socket.isClosed)
        h.advance(by: .milliseconds(100))
        #expect(home.socket.isClosed)
        #expect(h.factory.sockets.count == 2)

        // 振铃中断了不影响：接回后 home 仍报 ringing，不重复报 incomingInvite。
        let home2 = await h.home(1)
        try await home2.accept()
        #expect(home2.controls.first?["t"] as? String == "attach")
        home2.state("ringing", callID: H.incomingID)
        h.drain(H.incomingID)
        await h.settle()
        #expect(h.callEvents == [.incomingInvite(callID: H.incomingID)])
    }

    @Test("明文模式的探活从连接通了算起：开机已久、上一条连接早就没消息了，新连接也不会一连上就判死",
          arguments: [false, true])
    func plaintextLivenessStartsAtReady(reconnect: Bool) async throws {
        let h = ChannelHarness(sealed: false)
        // 真实的 DispatchCallScheduler 返回开机以来的时间，远大于 15 秒。
        h.advance(by: .seconds(3600))
        let id = H.outgoingID
        let start = Pending { try await h.transport.startCall(to: H.number, callID: id) }
        var home = await h.home(0)
        try await home.accept()
        try await start.value()
        if reconnect {
            // 上一条连接 15 秒收不到任何东西判死；重连后的新连接不能沿用那个"最后收到"的时刻。
            home.state("dialing", callID: id)
            h.advance(by: .seconds(16))
            #expect(home.socket.isClosed)
            home = await h.home(1)
            try await home.accept()
            #expect(home.controls.first?["t"] as? String == "attach")
        } else {
            #expect(home.controls.first?["t"] as? String == "dial")
        }
        h.advance(by: .zero)
        h.drain(id)
        #expect(!home.socket.isClosed, "刚连上、刚发出 dial / attach 就被看门狗判死")
        home.state("dialing", callID: id)
        h.advance(by: .seconds(14))
        #expect(!home.socket.isClosed)
        #expect(h.factory.sockets.count == (reconnect ? 2 : 1))
    }

    @Test("通道在 attach / dial 之前就断了、HTTP 接口回 401（明文：升级被拒；密封：设备已撤销，握手后被关）→ 立刻按需要重新配对结束（不白等宽限期），之后 register 抛 unauthorized",
          arguments: [false, true])
    func channelRefusedWithRevokedCredentials(sealed: Bool) async throws {
        let h = ChannelHarness(sealed: sealed)
        h.fallback.setStatusError(.unauthorized)
        let rejections = Counter()
        h.transport.onCredentialsRejected = { rejections.value += 1 }
        let id = H.outgoingID
        let start = Pending { try await h.transport.startCall(to: H.number, callID: id) }
        let home = await h.home(0)
        if sealed {
            // 网关不认这把设备密钥：读完握手消息 1 就关通道（transport.md 4.2），不回 401。
            home.socket.open()
            await waitUntil("握手消息 1") { home.socket.sent.count == 1 }
            home.socket.drop(code: 1008)
        } else {
            // Network.framework 对 401 的升级应答只报"连接中止"，和连不上没区别。
            home.socket.drop()
        }
        do {
            try await start.value()
            Issue.record("startCall 应该失败")
        } catch GatewayError.unauthorized {}
        await h.waitForEvent(.ended(callID: id, cause: .callChannelUnauthorized()))
        #expect(h.fallback.statusCalls == 1)
        guard case .failed(let text) = TransportEndCause.callChannelUnauthorized() else { return }
        #expect(h.transport.registrationState == .failed(text))
        await #expect(throws: GatewayError.unauthorized) { try await h.transport.register() }
        h.advance(by: .seconds(1))
        #expect(h.factory.sockets.count == 1, "凭据已失效就不再重连")
        #expect(rejections.value == 1, "app 靠这个回调及时回到配对界面（密封模式下事件流不回 401）")
    }

    @Test("明文模式：升级失败但凭据没问题（网关连不上）→ 照常重连；每通只核实一次")
    func plaintextUpgradeFailedButCredentialsFine() async throws {
        let h = ChannelHarness(sealed: false)
        let id = H.outgoingID
        let start = Pending { try await h.transport.startCall(to: H.number, callID: id) }
        await h.home(0).socket.drop()
        await waitUntil("核实凭据") { h.fallback.statusCalls == 1 }
        h.advance(by: .zero)
        let second = await h.home(1)
        second.socket.drop()
        h.advance(by: .milliseconds(250))
        let third = await h.home(2)
        try await third.accept()
        try await start.value()
        #expect(third.controls.first?["t"] as? String == "dial")
        await h.settle()
        #expect(h.fallback.statusCalls == 1)
        #expect(!h.callEvents.contains { if case .ended = $0 { true } else { false } })
    }

    @Test("两个方向都有音频在流时不 ping")
    func noPingWhileAudioFlows() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        h.transport.audioSessionDidChange(isActive: true)
        h.drain(id)
        for seq in 0..<12 {
            h.advance(by: .milliseconds(500))
            home.sendAudio(seq: UInt32(seq))
            h.tickEngine(frames: 1, callID: id)
        }
        #expect(!home.controlTypes.contains("ping"))
        #expect(h.factory.sockets.count == 1)
    }

    @Test("通话中 600 ms 没有音频帧：判定路径已死，重连并 attach 同一个 call_id")
    func audioGapIsDeadPath() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        await h.waitForEvent(.connected(callID: id))
        // 振铃、接通后还没有音频时不按 600 ms 判。
        h.advance(by: .seconds(1))
        #expect(!home.socket.isClosed)

        home.sendAudio(seq: 0)
        h.advance(by: .milliseconds(599))
        #expect(!home.socket.isClosed)
        h.advance(by: .milliseconds(1))
        #expect(home.socket.isClosed)
        let home2 = await h.home(1)
        try await home2.accept()
        let attach = try #require(home2.controls.first)
        #expect(attach["t"] as? String == "attach")
        #expect(attach["call_id"] as? String == id)
    }

    @Test("接通后一帧音频都没有（通道本身通着）：3 秒后重连，最多 2 次；之后不再等第一帧，连接照常挂着，通话不结束、能挂断")
    func noAudioAfterActive() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        try await h.transport.register()
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        await h.waitForEvent(.connected(callID: id))
        h.advance(by: .milliseconds(2_999))
        #expect(!home.socket.isClosed)
        h.advance(by: .milliseconds(1))
        #expect(home.socket.isClosed, "第 1 次重连")

        // 接回后 home 照样报 active，还是没有音频。
        let home2 = await h.home(1)
        try await home2.accept()
        #expect(home2.controls.first?["t"] as? String == "attach")
        home2.state("active", callID: id)
        h.drain(id)
        h.advance(by: .seconds(3))
        #expect(home2.socket.isClosed, "第 2 次重连")

        // 次数用完：这条连接上等满 3 秒也不断，home 再报一次 active 也不重新等第一帧。
        let home3 = await h.home(2)
        try await home3.accept()
        home3.state("active", callID: id)
        h.drain(id)
        h.advance(by: .seconds(3))
        #expect(!home3.socket.isClosed)
        home3.state("active", callID: id)
        h.drain(id)
        h.advance(by: .seconds(10))
        h.drain(id)
        #expect(!home3.socket.isClosed, "没有声音也不结束、不再重连")
        await h.settle()
        #expect(h.factory.sockets.count == 3)
        #expect(!h.callEvents.contains { if case .ended = $0 { true } else { false } }, "不因没有声音结束通话")
        #expect(h.transport.registrationState == .registered)

        // 通话还在，用户能照常挂断：hangup 走通道告诉 home。
        try await h.transport.end(callID: id, reason: .normal)
        let hangup = try #require(home3.controls.last)
        #expect(hangup["t"] as? String == "hangup")
        #expect(hangup["reason"] as? String == "normal")
        home3.state("ended", callID: id, result: "answered")
        await waitUntil("link 收尾") { h.link(id) == nil }
        #expect(h.fallback.hungUpIDs.isEmpty)
    }

    @Test("收到任何一帧音频：等第一帧的重连次数清零、规则重新生效")
    func silentReconnectCountResetsOnAudio() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        await h.waitForEvent(.connected(callID: id))
        h.advance(by: .seconds(3))
        #expect(home.socket.isClosed)
        let home2 = await h.home(1)
        try await home2.accept()
        home2.state("active", callID: id)
        h.drain(id)
        h.advance(by: .seconds(3))
        #expect(home2.socket.isClosed)

        // 第 3 条连接：次数已用完，等满 3 秒也不断；之后来了一帧音频，再按原来的 600 ms 规则断流重连。
        let home3 = await h.home(2)
        try await home3.accept()
        home3.state("active", callID: id)
        h.drain(id)
        h.advance(by: .seconds(3))
        #expect(!home3.socket.isClosed)
        home3.sendAudio(seq: 0)
        h.drain(id)
        h.advance(by: .milliseconds(600))
        #expect(home3.socket.isClosed)

        // 收到过音频，又能重连 2 次；第 6 条连接又用完了，挂着。
        for index in 3...5 {
            let peer = await h.home(index)
            try await peer.accept()
            peer.state("active", callID: id)
            h.drain(id)
            h.advance(by: .seconds(3))
            #expect(peer.socket.isClosed == (index < 5), "第 \(index + 1) 条连接")
        }
        await h.settle()
        #expect(!h.callEvents.contains { if case .ended = $0 { true } else { false } })
        #expect(h.factory.sockets.count == 6)
    }

    @Test("通话结束时的音频统计：音频会话中途失效（引擎自己的统计清零）前后的都算上")
    func callAudioStatsSpanEngineRestarts() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        h.transport.audioSessionDidChange(isActive: true)
        h.drain(id)
        let link = try #require(h.link(id))
        for seq in 0..<5 {
            home.sendAudio(seq: UInt32(seq))
            h.tickEngine(frames: 1, callID: id)
        }
        let firstSent = h.engine.stats.uplink.framesSent
        #expect(firstSent > 0)

        h.transport.audioSessionDidChange(isActive: false)
        h.drain(id)
        #expect(h.engine.stats.playout.receivedFrames == 0, "引擎停下时清零自己的统计")
        h.transport.audioSessionDidChange(isActive: true)
        h.drain(id)
        for seq in 5..<8 {
            home.sendAudio(seq: UInt32(seq))
            h.tickEngine(frames: 1, callID: id)
        }
        let secondSent = h.engine.stats.uplink.framesSent

        try await h.transport.end(callID: id, reason: .normal)
        link.drain()
        let stats = link.accumulatedAudioStats()
        #expect(stats.playout.receivedFrames == 8)
        #expect(stats.uplink.framesSent == firstSent + secondSent)
        #expect(stats.playout.lostFrames == 0)
    }

    // MARK: - 音频

    @Test("音频两个方向：下行进抖动缓冲（激活前也收），上行每条连接 seq 从 0 起；密封帧长度")
    func audioBothWays() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        // 音频会话还没激活：下行照收。
        for seq in 0..<5 { home.sendAudio(seq: UInt32(seq)) }
        h.drain(id)
        #expect(h.engine.stats.playout.receivedFrames == 5)
        #expect(!h.engine.isRunning)
        #expect(home.audio.isEmpty, "引擎没启动之前没有上行")

        h.transport.audioSessionDidChange(isActive: true)
        h.drain(id)
        #expect(h.engine.isRunning)
        h.tickEngine(frames: 10, callID: id)
        let uplink = home.audio
        #expect(uplink.count >= 8)
        #expect(uplink.map(\.seq) == Array(0..<UInt32(uplink.count)))
        #expect(uplink.allSatisfy { $0.payload.count == 160 })

        // 密封帧：握手消息 1 是 96 字节；短控制消息明文 257 + tag 16；音频 5 + 160 + 16，不填充。
        let raw = home.socket.sent
        #expect(raw[0].count == 96)
        #expect(raw[1].count == 257 + 16)
        #expect(raw.suffix(uplink.count).allSatisfy { $0.count == 5 + 160 + 16 })

        // 会话失效：引擎停下。
        h.transport.audioSessionDidChange(isActive: false)
        h.drain(id)
        #expect(!h.engine.isRunning)
    }

    @Test("上行只在这条连接收到第一条 state 之后才发：之前引擎出的帧丢掉，不攒；之后 seq 从 0 起", arguments: [false, true])
    func uplinkWaitsForFirstState(sealed: Bool) async throws {
        let h = ChannelHarness(sealed: sealed)
        let id = H.outgoingID
        // 音频会话先激活（去电时 CallKit 很早就激活），引擎已经在出帧。
        h.transport.audioSessionDidChange(isActive: true)
        let start = Pending { try await h.transport.startCall(to: H.number, callID: id) }
        let home = await h.home(0)
        try await home.accept()
        try await start.value()
        h.tickEngine(frames: 10, callID: id)
        #expect(home.controls.map { $0["t"] as? String } == ["dial"])
        #expect(home.audio.isEmpty, "dial 之后、state 之前不发上行")
        home.state("dialing", callID: id)
        h.drain(id)
        h.tickEngine(frames: 10, callID: id)
        let uplink = home.audio
        #expect(uplink.count >= 8)
        #expect(uplink.first?.seq == 0)
    }

    @Test("静音：照常每 20 ms 发一帧，内容是 μ-law 静音")
    func muteSendsSilence() async throws {
        let h = ChannelHarness(microphone: .echo)
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        h.transport.audioSessionDidChange(isActive: true)
        h.drain(id)

        let tone = Self.tone()
        var seq: UInt32 = 0
        func exchange(_ frames: Int) {
            for _ in 0..<frames {
                home.sendAudio(seq: seq, payload: tone)
                seq += 1
                h.tickEngine(frames: 1, callID: id)
            }
        }
        exchange(40)
        let beforeMute = home.audio
        #expect(beforeMute.contains { $0.payload.contains { $0 != MuLaw.silence } }, "回声麦克风应当把对方的声音送回去")

        h.transport.setMuted(true, callID: id)
        exchange(30)
        let afterMute = home.audio.dropFirst(beforeMute.count + 1)
        #expect(afterMute.count >= 25, "静音时也要保持节奏")
        #expect(afterMute.allSatisfy { $0.payload.allSatisfy { $0 == MuLaw.silence } })
        #expect(h.engine.isMuted)

        h.transport.setMuted(false, callID: id)
        exchange(20)
        #expect(home.audio.suffix(5).contains { $0.payload.contains { $0 != MuLaw.silence } })
    }

    @Test("录音：引擎把混音交给 recordingSink")
    func recordingSink() async throws {
        let h = ChannelHarness()
        let sink = CollectingSink()
        h.transport.recordingSink = sink
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        h.transport.audioSessionDidChange(isActive: true)
        h.drain(id)
        for seq in 0..<20 {
            home.sendAudio(seq: UInt32(seq))
            h.tickEngine(frames: 1, callID: id)
        }
        #expect(sink.samples >= 160 * 15)
    }

    // MARK: - 断线与接回

    @Test("通话中通道断了：立即重连，attach 同一个 call_id，音频继续；不重复报 connected")
    func reconnectMidCall() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        h.transport.audioSessionDidChange(isActive: true)
        h.drain(id)
        for seq in 0..<5 { home.sendAudio(seq: UInt32(seq)) }
        h.tickEngine(frames: 5, callID: id)
        #expect(!home.audio.isEmpty)

        home.socket.drop()
        h.advance(by: .zero)
        let home2 = await h.home(1)
        try await home2.accept()
        #expect(home2.controls.first?["t"] as? String == "attach")
        #expect(home2.controls.first?["call_id"] as? String == id)
        home2.state("active", callID: id)
        // 新连接上 home 的下行 seq 重新从 0 起；引擎看到的是连续的。
        for seq in 0..<5 { home2.sendAudio(seq: UInt32(seq)) }
        h.tickEngine(frames: 5, callID: id)
        #expect(h.engine.stats.playout.receivedFrames == 10)
        #expect(h.engine.stats.playout.lostFrames == 0)
        // 上行 seq 每条连接从 0 起。
        #expect(home2.audio.first?.seq == 0)
        #expect(!home2.controlTypes.contains("answer"), "已经接通，不重发 answer")

        await h.settle()
        #expect(h.callEvents.filter { $0 == .connected(callID: id) }.count == 1)
        #expect(!h.callEvents.contains { if case .ended = $0 { true } else { false } })
    }

    @Test("接听发出后、active 之前断了：接回后 home 仍报 ringing 就再发 answer")
    func answerResentAfterReconnect() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.socket.drop()
        h.advance(by: .zero)
        let home2 = await h.home(1)
        try await home2.accept()
        home2.state("ringing", callID: id)
        await home2.waitFor(control: "answer")
    }

    @Test("宽限期内没接回：报 ended(通话中断)，注册状态变成失败")
    func graceExpiry() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        try await h.transport.register()
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        await h.waitForEvent(.connected(callID: id))

        home.socket.drop()
        h.advance(by: .milliseconds(9_900))
        await h.settle()
        #expect(!h.callEvents.contains { if case .ended = $0 { true } else { false } })
        #expect(h.factory.sockets.count >= 2, "宽限期内一直在重连")

        h.advance(by: .milliseconds(100))
        await h.waitForEvent(.ended(callID: id, cause: .failed("通话中断")))
        await h.waitForEvent(.registrationChanged(.failed("通话中断")))
        #expect(h.factory.sockets.allSatisfy { $0.isClosed })
        await waitUntil("link 收尾") { h.link(id) == nil }
        h.drain(id)
        #expect(!h.engine.isRunning)
    }

    @Test("断线期间挂断：通道上发不出去，走 HTTP 兜底", arguments: [
        (TransportHangupReason.normal, "hangup"),
        (.declined, "reject"),
    ])
    func hangupWhileReconnecting(reason: TransportHangupReason, expected: String) async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        home.socket.drop()
        try await h.transport.end(callID: id, reason: reason)
        switch expected {
        case "hangup": #expect(h.fallback.hungUpIDs == [id])
        default: #expect(h.fallback.rejectedIDs == [id])
        }
        await waitUntil("link 收尾") { h.link(id) == nil }
        await h.settle()
        #expect(h.callEvents == [.incomingInvite(callID: id)])
    }

    @Test("有更好的路径：当前连接还能用就不换线（不断音）；当前路径真的不可用时才断开重连")
    func betterPathKeepsWorkingConnection() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        await h.waitForEvent(.connected(callID: id))

        home.socket.emit(.betterPathAvailable)
        h.advance(by: .zero)
        h.drain(id)
        #expect(!home.socket.isClosed, "能用的连接不能为了换路径先拆掉")
        #expect(h.factory.sockets.count == 1)
        home.sendAudio(seq: 0)
        h.drain(id)
        #expect(h.engine.stats.playout.receivedFrames == 1)

        home.socket.emit(.viabilityChanged(false))
        #expect(home.socket.closeCode == 1001)
        h.advance(by: .zero)
        let home2 = await h.home(1)
        try await home2.accept()
        #expect(home2.controls.first?["t"] as? String == "attach")
    }

    @Test("来电振铃中通道断了：过了 10 秒宽限期也不结束（home 照常振铃，6.4），按封顶退避一直重连；接回后照常接听")
    func ringingSurvivesChannelLoss() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        try await h.transport.register()
        let home = try await h.ringingIncoming(id)
        home.socket.drop()
        // 30 秒里每次重连都连不上（连接一直不 ready，5 秒超时）。
        h.advance(by: .seconds(30))
        await h.settle()
        #expect(!h.callEvents.contains { if case .ended = $0 { true } else { false } }, "振铃中的来电不能因为通道不通就在本机结束")
        await h.waitForEvent(.registrationChanged(.failed("通话中断")))
        let attempts = h.factory.sockets.count
        #expect(attempts >= 5, "一直在重连")
        h.advance(by: .seconds(10))
        #expect(h.factory.sockets.count >= attempts + 1, "退避封顶，不会越等越久")

        for _ in 0..<50 where h.factory.sockets.last?.isClosed ?? true { h.advance(by: .milliseconds(100)) }
        try #require(h.factory.sockets.last?.isClosed == false, "还在重连")
        let back = await h.home(h.factory.sockets.count - 1)
        try await back.accept()
        #expect(back.controls.first?["t"] as? String == "attach")
        back.state("ringing", callID: id)
        await waitUntil("接回后注册状态恢复") {
            h.events.last { if case .registrationChanged = $0 { true } else { false } } == .registrationChanged(.registered)
        }
        try await h.transport.answer(callID: id)
        #expect(back.controlTypes.contains("answer"))
        back.state("active", callID: id)
        await h.waitForEvent(.connected(callID: id))
        #expect(h.callEvents == [.incomingInvite(callID: id), .connected(callID: id)])
        #expect(h.fallback.rejectedIDs.isEmpty && h.fallback.hungUpIDs.isEmpty, "不能替用户把还在振铃的来电挂掉")
    }

    @Test("振铃中断线、一直在重连时点了接听：从点接听起按 10 秒宽限期算，接不回就让接听失败、报通话中断")
    func answerDuringRingingOutage() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        home.socket.drop()
        h.advance(by: .seconds(20))
        let answer = Pending { try await h.transport.answer(callID: id) }
        await h.settle()
        h.drain(id)
        h.advance(by: .milliseconds(9_900))
        await h.settle()
        #expect(!answer.isDone)
        #expect(!h.callEvents.contains { if case .ended = $0 { true } else { false } })
        h.advance(by: .milliseconds(200))
        await h.waitForEvent(.ended(callID: id, cause: .failed("通话中断")))
        await #expect(throws: GatewayError.self) { try await answer.value() }
    }

    @Test("振铃中一直连不上：到 ringingHold 才放弃（远长于运营商振铃时长），本机报通话中断，不替用户挂掉")
    func ringingHoldLimit() async throws {
        let h = ChannelHarness(timing: .init(ringingHold: .seconds(40)))
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        home.socket.drop()
        h.advance(by: .milliseconds(39_900))
        await h.settle()
        #expect(!h.callEvents.contains { if case .ended = $0 { true } else { false } })
        h.advance(by: .milliseconds(200))
        await h.waitForEvent(.ended(callID: id, cause: .failed("通话中断")))
        await waitUntil("link 收尾") { h.link(id) == nil }
        #expect(h.fallback.rejectedIDs.isEmpty && h.fallback.hungUpIDs.isEmpty)
    }

    @Test("上一通结束后音频会话状态清零：上一通的 didDeactivate 还没到就来了下一通，振铃时不启动引擎；本通激活后照常启动")
    func audioSessionStateClearedBetweenCalls() async throws {
        let h = ChannelHarness()
        let first = H.outgoingID
        let home = try await h.dialing(first)
        h.transport.audioSessionDidChange(isActive: true)
        h.drain(first)
        #expect(h.engine.isRunning)
        let firstLink = try #require(h.link(first))
        home.state("ended", callID: first, result: "answered")
        await waitUntil("第一通收尾") { h.link(first) == nil }
        firstLink.drain()
        #expect(!h.engine.isRunning)
        #expect(!h.transport.isAudioSessionActive)

        let second = H.incomingID
        await h.transport.prepareIncoming(callID: second)
        let home2 = await h.home(1)
        try await home2.accept()
        home2.state("ringing", callID: second)
        await h.waitForEvent(.incomingInvite(callID: second))
        h.drain(second)
        #expect(!h.engine.isRunning, "振铃时不能凭上一通的会话状态启动引擎")
        try await h.transport.answer(callID: second)
        home2.state("active", callID: second)
        h.transport.audioSessionDidChange(isActive: true)
        h.drain(second)
        #expect(h.engine.isRunning)
        h.tickEngine(frames: 10, callID: second)
        #expect(home2.audio.count >= 8)
    }

    @Test("本机挂断后、link 收尾之前就到了下一通的 didActivate：不被上一通的收尾清掉")
    func activationForNextCallSurvivesLingeringLink() async throws {
        let h = ChannelHarness()
        let first = H.outgoingID
        let home = try await h.dialing(first)
        home.state("active", callID: first)
        h.transport.audioSessionDidChange(isActive: true)
        try await h.transport.end(callID: first, reason: .normal)
        #expect(!h.transport.isAudioSessionActive)
        // 上一通的 didDeactivate、下一通的 didActivate 都到了，上一通的通道还在等 home 关闭。
        h.transport.audioSessionDidChange(isActive: false)
        h.transport.audioSessionDidChange(isActive: true)
        #expect(h.link(first) != nil)
        h.advance(by: .seconds(1))
        await waitUntil("第一通收尾") { h.link(first) == nil }
        #expect(h.transport.isAudioSessionActive)
    }

    @Test("来电接通之前不发上行：振铃时引擎在跑也不把麦克风送出去；active 之后才发，seq 从 0 起")
    func noUplinkBeforeIncomingIsActive() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        h.transport.audioSessionDidChange(isActive: true)
        h.drain(id)
        #expect(h.engine.isRunning)
        h.tickEngine(frames: 10, callID: id)
        #expect(home.audio.isEmpty, "振铃中")
        try await h.transport.answer(callID: id)
        h.tickEngine(frames: 10, callID: id)
        #expect(home.audio.isEmpty, "answer 已发出、home 还没报 active")
        home.state("active", callID: id)
        h.drain(id)
        h.tickEngine(frames: 10, callID: id)
        #expect(home.audio.count >= 8)
        #expect(home.audio.first?.seq == 0)
    }

    @Test("路径不可用、edge 报 home 不在线（4503）、消息被篡改：都按断线处理")
    func otherDeadPaths() async throws {
        let h = ChannelHarness()
        let home = try await h.ringingIncoming()
        home.socket.emit(.viabilityChanged(false))
        #expect(home.socket.isClosed)
        h.advance(by: .zero)

        let home2 = await h.home(1)
        home2.socket.open()
        home2.socket.drop(code: 4503)
        h.advance(by: .milliseconds(250))

        let home3 = await h.home(2)
        try await home3.accept()
        home3.deliverGarbage()
        #expect(home3.socket.isClosed)
        h.advance(by: .milliseconds(500))
        _ = await h.home(3)
    }

    @Test("握手应答验证不过：断开重连")
    func badHandshakeReply() async throws {
        let h = ChannelHarness()
        await h.transport.prepareIncoming(callID: H.incomingID)
        let home = await h.home(0)
        home.socket.open()
        await waitUntil("握手消息 1") { home.socket.sent.count == 1 }
        home.socket.deliver(Data(repeating: 7, count: 48))
        #expect(home.socket.isClosed)
        #expect(home.socket.sent.count == 1, "握手不成功不能发 attach")
        h.advance(by: .zero)
        _ = await h.home(1)
    }

    @Test("连接一直不 ready：5 秒超时后重连")
    func connectTimeout() async throws {
        let h = ChannelHarness()
        await h.transport.prepareIncoming(callID: H.incomingID)
        let home = await h.home(0)
        h.advance(by: .milliseconds(4_999))
        #expect(!home.socket.isClosed)
        h.advance(by: .milliseconds(1))
        #expect(home.socket.isClosed)
        _ = await h.home(1)
    }

    // MARK: - 模式

    @Test("密封模式：地址是 {root}/c，不带 Authorization（不把 token 交给中转）")
    func sealedAddressing() async throws {
        let h = ChannelHarness()
        await h.transport.prepareIncoming(callID: H.incomingID)
        let home = await h.home(0)
        #expect(home.socket.url.absoluteString == "wss://relay.example.com/a/phone-secret/c")
        #expect(home.socket.headers.isEmpty)
    }

    @Test("明文模式（6.6）：/v1/call 带 Bearer；消息不加密，就是 6.1 的明文")
    func plaintextMode() async throws {
        let h = ChannelHarness(sealed: false)
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        #expect(home.socket.url.absoluteString == "ws://gateway.example.com:8080/v1/call")
        #expect(home.socket.headers == ["Authorization": "Bearer tok-test"])

        let first = home.socket.sent[0]
        #expect(first.count == 257)
        #expect(first.first == CallChannelMessage.controlType)
        guard case .control(let json) = try CallChannelMessage(decoding: first) else {
            Issue.record("第一条应当是控制消息")
            return
        }
        let attach = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(attach["t"] as? String == "attach")

        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        h.transport.audioSessionDidChange(isActive: true)
        h.drain(id)
        home.sendAudio(seq: 0)
        h.tickEngine(frames: 3, callID: id)
        let audio = try #require(home.socket.sent.last)
        #expect(audio.count == 5 + 160)
        #expect(audio.first == CallChannelMessage.audioType)
        #expect(h.engine.stats.playout.receivedFrames == 1)
    }

    // MARK: - 其他控制

    @Test("DTMF：通道对上之后发 dtmf；没对上时抛错")
    func dtmf() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        await #expect(throws: GatewayError.self) { try await h.transport.sendDTMF("1", callID: id) }
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        try await h.transport.sendDTMF("12#", callID: id)
        let dtmf = try #require(home.controls.last)
        #expect(dtmf["t"] as? String == "dtmf")
        #expect(dtmf["digits"] as? String == "12#")
    }

    @Test("注册：不碰网络，报一次 registered；密封凭据坏了抛 unauthorized")
    func registration() async throws {
        let h = ChannelHarness()
        try await h.transport.register()
        try await h.transport.register()
        await h.settle()
        #expect(h.events == [.registrationChanged(.registered)])
        #expect(h.factory.sockets.isEmpty)
        await h.transport.unregister()
        #expect(h.transport.registrationState == .registered)

        let broken = Credentials(
            baseURL: URL(string: "https://relay.example.com/a/phone-secret")!, deviceID: "d", token: "t",
            pushKey: "k", homePublicKey: Data(repeating: 1, count: 32), devicePrivateKey: nil
        )
        let transport = GatewayCallTransport(credentials: broken)
        await #expect(throws: GatewayError.unauthorized) { try await transport.register() }
    }

    @Test("对不存在的通话挂断、静音是无害的空操作")
    func unknownCallIsHarmless() async throws {
        let h = ChannelHarness()
        try await h.transport.end(callID: "nope", reason: .normal)
        h.transport.setMuted(true, callID: "nope")
        #expect(h.fallback.hungUpIDs.isEmpty)
        #expect(h.factory.sockets.isEmpty)
    }

    /// 400 Hz、幅度约 8000 的正弦，一帧 μ-law。
    static func tone() -> Data {
        let samples = (0..<160).map { i in Int16(8000 * sin(2 * Double.pi * 400 * Double(i) / 8000)) }
        return Data(MuLaw.encode(samples))
    }
}

/// 在主 actor 上计数。
@MainActor
private final class Counter {
    var value = 0
}
