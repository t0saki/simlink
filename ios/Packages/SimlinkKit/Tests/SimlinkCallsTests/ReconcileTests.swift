import Foundation
import Testing
@testable import SimlinkCalls

/// 和服务端对账、失败后的收尾、时钟偏差（calls-1/2/3/4、api-9/10、spec-3）。
@MainActor
@Suite("对账与收尾")
struct ReconcileTests {
    init() {
        // 断言按中文原文写：固定成简体中文，不受跑测试那台机器的语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    private func record(
        _ id: String, _ direction: CallRecord.Direction, startMs: Int64,
        answered: Bool = false, result: CallRecord.Result? = nil
    ) -> CallRecord {
        CallRecord(
            id: id, peer: Harness.caller, direction: direction, startTimestamp: startMs,
            answerTimestamp: answered ? startMs : nil, result: result
        )
    }

    // MARK: - 本地有通话

    @Test("事件流断线期间对方挂断：对账时按服务端结果结束本地通话，并收掉 SIP")
    func reconcileEndsStaleLiveCall() async throws {
        let h = Harness()
        let id = try await h.activeOutgoing()
        h.client.setRecord(record(id, .outgoing, startMs: h.nowMs, answered: true, result: .answered))

        await h.manager.reconcile(unfinished: [])
        #expect(h.phase == .ended(.remoteHangUp))
        #expect(h.client.lookedUpIDs == [id])
        #expect(h.transport.calls.contains(.end(id, .normal)))
        #expect(!h.manager.hasLiveCall)
    }

    @Test("对账查到 404：本地通话按已结束处理")
    func reconcileNotFound() async {
        let h = Harness()
        await h.activeIncoming("in-1")
        await h.manager.reconcile(unfinished: [])
        #expect(h.phase == .ended(.remoteHangUp))
    }

    @Test("对账时网络失败或服务端仍在进行：本地通话不动，其他记录也不动")
    func reconcileKeepsLiveCall() async throws {
        let h = Harness()
        let id = try await h.activeOutgoing()
        h.client.setLookupError(.transport("down"))
        let other = record("out-old", .outgoing, startMs: h.nowMs - 600_000)
        await h.manager.reconcile(unfinished: [other])
        #expect(h.phase == .active)

        h.client.setLookupError(nil)
        h.client.setRecord(record(id, .outgoing, startMs: h.nowMs, answered: true))
        await h.manager.reconcile(unfinished: [other])
        #expect(h.phase == .active)
        #expect(h.client.hungUpIDs.isEmpty)
    }

    @Test("去电请求还在途时对账：服务端可能还没记录，不查也不结束")
    func reconcileSkipsDialInFlight() async throws {
        let h = Harness()
        let gate = Gate()
        h.transport.startCallGate = gate
        try h.manager.startOutgoing(to: Harness.caller)
        await h.until("请求在途") { gate.waiterCount == 1 }
        await h.manager.reconcile(unfinished: [])
        #expect(h.client.lookedUpIDs.isEmpty)
        #expect(h.phase == .dialing)
        gate.open()
    }

    // MARK: - 本地没有通话

    @Test("本地没有通话：振铃窗口内的未接来电重新振铃，其余残留让网关挂掉")
    func reconcileWithoutLocalCall() async {
        let h = Harness()
        h.manager.serverClockOffset = 0
        let ringing = record("in-ring", .incoming, startMs: h.nowMs - 10_000)
        let stale = record("in-stale", .incoming, startMs: h.nowMs - 90_000)
        let answered = record("in-answered", .incoming, startMs: h.nowMs - 20_000, answered: true)
        let outgoing = record("out-ghost", .outgoing, startMs: h.nowMs - 5_000)

        await h.manager.reconcile(unfinished: [stale, answered, ringing, outgoing])
        #expect(h.session?.id == "in-ring")
        #expect(h.phase == .incomingRinging)
        await h.until("callReady") { h.client.callReadyIDs == ["in-ring"] }
        #expect(Set(h.client.hungUpIDs) == ["in-stale", "in-answered", "out-ghost"])
        #expect(h.ui.incomingReports == [.incoming("in-ring", Harness.caller)])

        // 被清掉的通话随后再来的事件不会振铃。
        h.source.send(.call(record("out-ghost", .outgoing, startMs: h.nowMs)))
        h.source.send(.call(record("in-stale", .incoming, startMs: h.nowMs)))
        await h.settle()
        #expect(h.session?.id == "in-ring")
        #expect(h.client.rejectedIDs.isEmpty)
    }

    @Test("本机处理过（拒接过）的来电不会因对账重新振铃，只让网关挂掉")
    func reconcileDoesNotReringHandledCall() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.manager.decline()
        await h.manager.reconcile(unfinished: [record("in-1", .incoming, startMs: h.nowMs)])
        #expect(h.ui.incomingReports.count == 1)
        #expect(h.client.hungUpIDs == ["in-1"])
    }

    @Test("不知道时钟偏差：对账用放宽的窗口，不把真来电清掉")
    func reconcileUnknownSkewUsesWideWindow() async {
        let h = Harness()
        // 网关钟慢 2 分钟：看起来振铃了 120 秒，其实刚开始。
        await h.manager.reconcile(unfinished: [record("in-1", .incoming, startMs: h.nowMs - 120_000)])
        #expect(h.session?.id == "in-1")
        #expect(h.client.hungUpIDs.isEmpty)

        let h2 = Harness()
        await h2.manager.reconcile(unfinished: [record("in-2", .incoming, startMs: h2.nowMs - 301_000)])
        #expect(h2.session == nil)
        #expect(h2.client.hungUpIDs == ["in-2"])
    }

    @Test("知道时钟偏差：按服务端时钟判断振铃窗口")
    func reconcileUsesClockOffset() async {
        let h = Harness()
        h.manager.serverClockOffset = -120
        // 服务端时间的"现在"开始振铃；本机时钟看是 120 秒前。
        await h.manager.reconcile(unfinished: [record("in-1", .incoming, startMs: h.nowMs - 120_000)])
        #expect(h.session?.id == "in-1")

        let h2 = Harness()
        h2.manager.serverClockOffset = 0
        await h2.manager.reconcile(unfinished: [record("in-2", .incoming, startMs: h2.nowMs - 61_000)])
        #expect(h2.session == nil)
        #expect(h2.client.hungUpIDs == ["in-2"])
    }

    @Test("网关挂断失败只记日志，对账照常继续")
    func reconcileHangUpFailureIsLogged() async {
        let h = Harness()
        h.client.setHangUpError(.transport("down"))
        await h.manager.reconcile(unfinished: [
            record("out-1", .outgoing, startMs: h.nowMs - 1_000),
            record("out-2", .outgoing, startMs: h.nowMs - 2_000),
        ])
        #expect(h.client.hungUpIDs == ["out-1", "out-2"])
        #expect(h.session == nil)
    }

    // MARK: - 通话中又来一通

    @Test("本地通话久无动静时来新来电：先核对，服务端已结束就结束旧的、正常振铃，不拒新来电")
    func busyRecheckFindsStaleCall() async throws {
        let h = Harness()
        let id = try await h.activeOutgoing()
        h.client.setRecord(record(id, .outgoing, startMs: h.nowMs, answered: true, result: .answered))
        h.clock.advance(by: .seconds(30))

        h.source.send(.call(h.incomingRecord("in-new")))
        await h.until("新来电振铃") { h.session?.id == "in-new" && h.phase == .incomingRinging }
        #expect(h.client.rejectedIDs.isEmpty)
        #expect(h.ui.endedReports.contains(.ended(id, .remoteHangUp)))
        await h.until("callReady") { h.client.callReadyIDs == ["in-new"] }
    }

    @Test("本地通话久无动静时来新来电：服务端仍在通话（或查不到网络）就照常拒新来电；核对期间重复事件不重复处理")
    func busyRecheckStillLive() async throws {
        let h = Harness()
        let id = try await h.activeOutgoing()
        h.client.setRecord(record(id, .outgoing, startMs: h.nowMs, answered: true))
        h.clock.advance(by: .seconds(30))

        h.source.send(.call(h.incomingRecord("in-new")))
        h.source.send(.call(h.incomingRecord("in-new")))
        await h.until("拒掉新来电") { h.client.rejectedIDs == ["in-new"] }
        await h.settle()
        #expect(h.client.rejectedIDs == ["in-new"])
        #expect(h.client.lookedUpIDs == [id])
        #expect(h.phase == .active)

        // 刚核对过：短时间内再来一通不再查。
        h.source.send(.call(h.incomingRecord("in-new2")))
        await h.until("拒掉第二通") { h.client.rejectedIDs == ["in-new", "in-new2"] }
        #expect(h.client.lookedUpIDs == [id])
    }

    @Test("本地通话刚有动静：来新来电直接拒，不查服务端")
    func busyWithoutRecheck() async throws {
        let h = Harness()
        _ = try await h.activeOutgoing()
        h.source.send(.call(h.incomingRecord("in-new")))
        await h.until("拒掉") { h.client.rejectedIDs == ["in-new"] }
        #expect(h.client.lookedUpIDs.isEmpty)
    }

    // MARK: - 过期判断与时钟偏差

    @Test("事件流来的来电不判过期：网关钟慢 90 秒也照常振铃并调 ready")
    func streamIncomingIgnoresStaleness() async {
        let h = Harness()
        h.source.send(.call(record("in-1", .incoming, startMs: h.nowMs - 90_000)))
        await h.until("振铃") { h.phase == .incomingRinging }
        await h.until("callReady") { h.client.callReadyIDs == ["in-1"] }
    }

    @Test("推送来的来电按校正后的时钟判过期")
    func pushUsesClockOffset() async {
        let h = Harness()
        h.manager.serverClockOffset = -120
        #expect(await h.reportIncoming("in-1", age: .seconds(120)) == .reported)
        h.manager.decline()
        #expect(await h.reportIncoming("in-2", age: .seconds(185)) == .expired)
    }

    @Test("过期且 mustReport 为 false：不向系统报告")
    func expiredWithoutMustReport() async {
        let h = Harness()
        let start = h.nowMs - 61_000
        let outcome = await h.manager.reportIncoming(
            callID: "in-1", from: Harness.caller, startTimestamp: start, mustReport: false
        )
        #expect(outcome == .expired)
        #expect(h.ui.reports.isEmpty)
        #expect(await h.reportIncoming("in-1") == .duplicate)
    }

    @Test("时钟偏差按往返中点估算")
    func clockOffsetEstimate() {
        let sent = Date(timeIntervalSince1970: 1_000)
        let received = Date(timeIntervalSince1970: 1_002)
        // 服务端在 1001 + 30 秒取的时间：服务端快 30 秒。
        let offset = CallManager.clockOffset(serverTimestamp: 1_031_000, sentAt: sent, receivedAt: received)
        #expect(abs(offset - 30) < 0.001)
    }

    @Test("服务端时间戳按偏差换算成本机时间作为来电开始时间")
    func startedAtUsesOffset() async {
        let h = Harness()
        h.manager.serverClockOffset = 30
        await h.manager.reportIncoming(callID: "in-1", from: Harness.caller, startTimestamp: h.nowMs + 30_000)
        #expect(h.session?.startedAt == Harness.baseDate.addingTimeInterval(h.clock.elapsed.seconds))
    }

    // MARK: - 发起 / 接听失败后的收尾

    @Test("去电发起抛错（含超时）：本地失败结束，并收掉 SIP 和网关两侧")
    func outgoingStartFailureCleansUp() async throws {
        let h = Harness()
        h.transport.startCallError = GatewayError.transport("timeout")
        let session = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("网关挂断") { h.client.hungUpIDs == [session.id] }
        #expect(h.phase == .ended(.failed("网络连接失败")))
        #expect(h.transport.calls.contains(.end(session.id, .normal)))
    }

    @Test("去电收尾时网关挂断失败：只记日志，结果不变")
    func outgoingCleanupFailureIsLogged() async throws {
        let h = Harness()
        h.transport.startCallError = GatewayError.transport("timeout")
        h.client.setHangUpError(.transport("down"))
        let session = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("尝试挂断") { h.client.hungUpIDs == [session.id] }
        #expect(h.phase == .ended(.failed("网络连接失败")))
    }

    @Test("接听抛普通错误：失败结束，并收掉 SIP 和网关两侧")
    func answerFailureCleansUp() async {
        let h = Harness()
        h.transport.answerError = GatewayError.transport("timeout")
        await h.ringingAwaitingInvite("in-1")
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.settle()
        h.manager.answer()
        await h.until("网关挂断") { h.client.hungUpIDs == ["in-1"] }
        #expect(h.transport.calls.contains(.end("in-1", .normal)))
        guard case .ended(.failed)? = h.phase else {
            Issue.record("应以失败结束")
            return
        }
    }

    @Test("接听时 409 call_ended / 404：对方已挂断，按未接结束，不显示接听失败", arguments: [
        GatewayError.server(status: 409, code: "call_ended", message: "通话已结束"),
        GatewayError.server(status: 404, code: "not_found", message: "通话不存在"),
    ])
    func answerWhenCallGone(error: GatewayError) async {
        let h = Harness()
        h.transport.answerError = error
        await h.ringingAwaitingInvite("in-1")
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.settle()
        h.manager.answer()
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.missed))
        await h.settle()
        #expect(h.client.hungUpIDs.isEmpty)
    }
}
