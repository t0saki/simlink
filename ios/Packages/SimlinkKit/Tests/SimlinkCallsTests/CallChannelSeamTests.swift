import Foundation
import Testing
@testable import SimlinkCalls

/// 为通话通道（docs/transport.md 第 6 节）加的接缝：`prepareIncoming`、`reportAnswerSent`、结果映射。
@MainActor
@Suite("通话通道接缝")
struct CallChannelSeamTests {
    init() {
        AppLanguage.pin(.simplifiedChinese)
    }

    @Test("来电：prepareIncoming 和 ready 并行调用，只调一次")
    func prepareIncomingRunsWithReady() async {
        let h = Harness()
        let gate = Gate()
        h.client.setCallReadyGate(gate)
        await h.reportIncoming("in-1")
        // ready 还卡着的时候通道就已经在准备了。
        await h.until("prepareIncoming") { h.transport.preparedCallIDs == ["in-1"] }
        await h.until("ready 在途") { h.client.callReadyIDs == ["in-1"] }
        gate.open()
        await h.until("等 INVITE") { h.clock.sleeperCount == 1 }
        #expect(h.transport.preparedCallIDs == ["in-1"])

        // 重复的通知不会再准备一次。
        #expect(await h.reportIncoming("in-1") == .duplicate)
        await h.settle()
        #expect(h.transport.preparedCallIDs == ["in-1"])
    }

    @Test("INVITE 先于通知到达（transport 自己对上了）：不再 prepareIncoming")
    func inviteFirstSkipsPrepare() async {
        let h = Harness()
        h.client.setRecord(h.incomingRecord("in-1"))
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("显示") { h.phase == .incomingRinging }
        await h.until("补查号码") { h.client.lookedUpIDs == ["in-1"] }
        await h.settle()
        #expect(h.transport.preparedCallIDs.isEmpty)
    }

    @Test("ready 先说已结束：不影响已经发起的准备，session 照常结束")
    func readyEndedAfterPrepare() async {
        let h = Harness()
        h.client.setCallReadyResults([.success(.ended(.missed))])
        await h.reportIncoming("in-1")
        await h.until("结束") { h.phase == .ended(.missed) }
        #expect(h.transport.preparedCallIDs == ["in-1"])
    }

    @Test("接听请求发出后立刻 reportAnswerSent，接通时再 reportConnected")
    func answerSentReported() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.settle()
        h.manager.answer()
        await h.until("answerSent") { h.ui.answerSentIDs == ["in-1"] }
        #expect(h.phase == .connecting)
        #expect(!h.ui.reports.contains(.connected("in-1")))

        h.transport.emit(.connected(callID: "in-1"))
        await h.until("通话中") { h.phase == .active }
        #expect(h.ui.reports.contains(.connected("in-1")))
        #expect(h.ui.answerSentIDs == ["in-1"])
    }

    @Test("INVITE 之前点接听：INVITE 到了、接听发出后才 reportAnswerSent")
    func answerQueuedBeforeInvite() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.manager.answer()
        await h.settle()
        #expect(h.ui.answerSentIDs.isEmpty)
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("answerSent") { h.ui.answerSentIDs == ["in-1"] }
        #expect(h.transport.calls.contains(.answer("in-1")))
    }

    @Test("接听发不出去：不 reportAnswerSent，按失败结束")
    func answerFailureNotReported() async {
        let h = Harness()
        h.transport.answerError = GatewayError.transport("down")
        await h.ringingAwaitingInvite("in-1")
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.settle()
        h.manager.answer()
        await h.until("失败") { h.phase?.isEnded == true }
        #expect(h.ui.answerSentIDs.isEmpty)
        if case .failed? = h.phase?.endReason {} else { Issue.record("应当按失败结束：\(String(describing: h.phase))") }
    }

    @Test("app 内界面模式：app 自己激活音频会话后直接通知 CallManager，转给路由和 transport")
    func audioSessionFromApp() async {
        let h = Harness()
        h.manager.audioSessionDidChange(isActive: true)
        h.manager.audioSessionDidChange(isActive: false)
        #expect(h.transport.calls == [.audioSession(true), .audioSession(false)])
        #expect(h.audio.audioSessionHistory == [true, false])
    }

    // MARK: - 结果映射

    @Test("state ended 的 result → 结束原因，和按服务端通话记录得出的一致", arguments: [
        // (result, 来电未接通时, 去电未接通时)
        ("answered_elsewhere", CallEndReason.answeredElsewhere, CallEndReason.noAnswer),
        ("rejected", .answeredElsewhere, .noAnswer),
        ("missed", .missed, .noAnswer),
        ("busy", .missed, .remoteBusy),
        ("cancelled", .missed, .noAnswer),
    ])
    func resultMapping(result: String, incoming: CallEndReason, outgoing: CallEndReason) async throws {
        let cause = TransportEndCause.callChannel(result: result)
        #expect(try await endReason(cause, direction: .incoming) == incoming)
        #expect(try await endReason(cause, direction: .outgoing) == outgoing)
    }

    @Test("result 的其余取值")
    func otherResults() {
        #expect(TransportEndCause.callChannel(result: "answered") == .remoteHangUp)
        #expect(TransportEndCause.callChannel(result: nil) == .remoteHangUp)
        #expect(TransportEndCause.callChannel(result: "failed") == .failed("对端返回失败"))
        #expect(TransportEndCause.callChannel(result: "weird") == .failed("对端返回失败"))
        #expect(TransportEndCause.callChannel(result: "failed", in: .english) == .failed("The other side reported a failure"))
        #expect(TransportEndCause.callChannelLost() == .failed("通话中断"))
        #expect(TransportEndCause.callChannelLost(in: .english) == .failed("The call dropped"))
    }

    @Test("error 的 code：已不存在按对方挂断（来电即未接），其余按失败并用 app 自己的文案", arguments: [
        ("not_found", TransportEndCause.remoteHangUp),
        ("call_ended", .remoteHangUp),
        ("busy", .failed("模块正在通话中")),
        ("modem_offline", .failed("模块不在线")),
        ("emergency_blocked", .failed("网关不允许拨打紧急号码")),
        ("bad_request", .failed("请求无效")),
        ("something_new", .failed("对端返回失败")),
    ])
    func errorMapping(code: String, expected: TransportEndCause) {
        #expect(TransportEndCause.callChannel(errorCode: code) == expected)
    }

    @Test("error not_found 让振铃中的来电按未接结束")
    func attachNotFoundIsMissed() async throws {
        #expect(try await endReason(.callChannel(errorCode: "not_found"), direction: .incoming) == .missed)
    }

    /// 让一通还没接通的电话收到这个 transport 结束原因，返回 `CallManager` 翻译出的结果。
    private func endReason(_ cause: TransportEndCause, direction: CallRecord.Direction) async throws -> CallEndReason? {
        let h = Harness()
        let callID: String
        switch direction {
        case .incoming:
            callID = "in-1"
            await h.ringingAwaitingInvite(callID)
            h.transport.emit(.incomingInvite(callID: callID))
        case .outgoing:
            callID = try h.manager.startOutgoing(to: Harness.caller).id
            await h.until("去电已发出") { h.transport.startedCallIDs.contains(callID) }
        }
        h.transport.emit(.ended(callID: callID, cause: cause))
        await h.until("结束") { h.phase?.isEnded == true }
        return h.phase?.endReason
    }
}
