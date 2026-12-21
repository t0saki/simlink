import Foundation
import Testing
@testable import SimlinkCalls

/// ready 和通话通道并行（api.md 6.1 要点 3）：ready 迟迟才有结果时，不能把已经在接通、已经接通的电话结束掉。
/// 另有推送里没带号码、之后才补上的情况。
@MainActor
@Suite("迟到的 ready、迟到的号码")
struct LateReadyTests {
    init() {
        AppLanguage.pin(.simplifiedChinese)
    }

    /// 来电报告后 ready 卡在路上；通道照常对上、用户接听、接通。返回时 ready 还没返回。
    private func activeWhileReadyStuck(_ h: Harness, gate: Gate) async {
        h.client.setCallReadyGate(gate)
        await h.reportIncoming("in-1")
        await h.until("ready 在途") { gate.waiterCount == 1 }
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.settle()
        h.manager.answer()
        await h.until("接听已下发") { h.transport.calls.contains(.answer("in-1")) }
        h.transport.emit(.connected(callID: "in-1"))
        await h.until("通话中") { h.phase == .active }
    }

    @Test("通道先接通，迟到的 ready 回 active：通话照常，不结束、不挂断")
    func lateReadyActiveKeepsCall() async {
        let h = Harness()
        let gate = Gate()
        h.client.setCallReadyResults([.success(.inProgress)])
        await activeWhileReadyStuck(h, gate: gate)

        gate.open()
        await h.settle()
        #expect(h.phase == .active)
        #expect(h.ui.endedReports.isEmpty)
        #expect(!h.transport.calls.contains { if case .end = $0 { true } else { false } })
        #expect(h.clock.sleeperCount == 0, "INVITE 已到，不再等")
    }

    @Test("通道先接通，ready 之后重试耗尽或响应解不开：通话照常，之后照样能挂断", arguments: [
        [GatewayError.transport("timeout"), .transport("timeout"), .transport("timeout")],
        [GatewayError.decoding("坏响应")],
    ])
    func lateReadyFailureKeepsCall(errors: [GatewayError]) async {
        let h = Harness()
        let gate = Gate()
        h.client.setCallReadyResults(errors.map { .failure($0) })
        await activeWhileReadyStuck(h, gate: gate)

        gate.open()
        for _ in 1..<errors.count { await h.advance(by: .seconds(1)) }
        await h.until("ready 都试完了") { h.client.callReadyIDs.count == errors.count }
        await h.settle()
        #expect(h.phase == .active)
        #expect(h.ui.endedReports.isEmpty)

        h.manager.hangUp()
        #expect(h.phase == .ended(.localHangUp))
        await h.until("通道挂断") { h.transport.calls.contains(.end("in-1", .normal)) }
        #expect(h.ui.endedReports == [.ended("in-1", .localHangUp)])
    }

    @Test("通道先接通，迟到的 ready 说已结束：照样结束")
    func lateReadyEndedEndsCall() async {
        let h = Harness()
        let gate = Gate()
        h.client.setCallReadyResults([.success(.ended(.answered))])
        await activeWhileReadyStuck(h, gate: gate)

        gate.open()
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.remoteHangUp))
    }

    @Test("INVITE 之前就点了接听，ready 失败：不结束，接着等 INVITE；INVITE 到了照常接听")
    func readyFailureAfterAnswerTapWaitsForInvite() async {
        let h = Harness(configuration: .init(setupAttempts: 1))
        h.client.setCallReadyResults([.failure(.transport("timeout"))])
        let gate = Gate()
        h.client.setCallReadyGate(gate)
        await h.reportIncoming("in-1")
        await h.until("ready 在途") { gate.waiterCount == 1 }
        h.manager.answer()
        #expect(h.phase == .connecting)

        gate.open()
        await h.until("开始等 INVITE") { h.clock.sleeperCount == 1 }
        #expect(h.phase == .connecting)
        #expect(h.ui.endedReports.isEmpty)

        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("接听已下发") { h.transport.calls.contains(.answer("in-1")) }
    }

    @Test("还在振铃、通道也没对上时 ready 失败：照旧按失败结束")
    func readyFailureWhileRingingStillFails() async {
        let h = Harness(configuration: .init(setupAttempts: 1))
        h.client.setCallReadyResults([.failure(.transport("timeout"))])
        await h.reportIncoming("in-1")
        await h.until("失败") { h.phase?.isEnded == true }
        guard case .failed? = h.phase?.endReason else {
            Issue.record("应当按失败结束：\(String(describing: h.phase))")
            return
        }
    }

    // MARK: - 推送里没带号码

    @Test("推送的 from 是空的，之后通话事件带来号码：补上，并通知系统界面")
    func emptyPushPeerFilledLater() async {
        let h = Harness()
        await h.reportIncoming("in-1", from: "")
        await h.until("开始等 INVITE") { h.clock.sleeperCount == 1 }
        #expect(h.ui.reports.first == .incoming("in-1", ""))
        #expect(h.session?.peer == "")

        h.source.send(.call(h.incomingRecord("in-1", peer: Harness.caller)))
        await h.until("补号码") { h.session?.peer == Harness.caller }
        #expect(h.ui.reports.contains(.peerUpdated("in-1", Harness.caller)))
    }

    @Test("真的隐藏号码：之后的事件也是空号码，不重复通知系统；有了号码之后不再被覆盖")
    func hiddenNumberStaysAndKnownNumberIsKept() async {
        let h = Harness()
        await h.reportIncoming("in-1", from: "")
        await h.until("开始等 INVITE") { h.clock.sleeperCount == 1 }
        h.source.send(.call(h.incomingRecord("in-1", peer: "")))
        await h.settle()
        #expect(!h.ui.reports.contains { if case .peerUpdated = $0 { true } else { false } })

        h.source.send(.call(h.incomingRecord("in-1", peer: Harness.caller)))
        await h.until("补号码") { h.session?.peer == Harness.caller }
        h.source.send(.call(h.incomingRecord("in-1", peer: "")))
        h.source.send(.call(h.incomingRecord("in-1", peer: "+8613900139000")))
        await h.settle()
        #expect(h.session?.peer == Harness.caller)
        #expect(h.ui.reports.filter { if case .peerUpdated = $0 { true } else { false } }.count == 1)
    }

    @Test("向系统报告来电期间就补到了号码：报告完成后补给系统界面")
    func peerFilledWhileReporting() async {
        let h = Harness()
        let gate = Gate()
        h.ui.incomingGate = gate
        let outcome = Task { await h.reportIncoming("in-1", from: "") }
        await h.until("报告在途") { gate.waiterCount == 1 }
        h.source.send(.call(h.incomingRecord("in-1", peer: Harness.caller)))
        await h.settle()
        #expect(!h.ui.reports.contains { if case .peerUpdated = $0 { true } else { false } }, "还没显示")

        gate.open()
        #expect(await outcome.value == .reported)
        #expect(h.ui.reports.contains(.peerUpdated("in-1", Harness.caller)))
        #expect(h.session?.peer == Harness.caller)
    }
}
