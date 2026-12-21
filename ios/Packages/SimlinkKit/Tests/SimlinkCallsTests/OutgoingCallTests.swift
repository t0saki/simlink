import Foundation
import Testing
@testable import SimlinkCalls

@MainActor
@Suite("去电")
struct OutgoingCallTests {
    init() {
        // 断言按中文原文写：固定成简体中文，不受跑测试那台机器的语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    @Test("正常流程：拨号 → 对方振铃 → 接通 → 本机挂断")
    func happyPath() async throws {
        let h = Harness()
        let session = try h.manager.startOutgoing(to: Harness.caller)
        #expect(session.phase == .dialing)
        #expect(session.direction == .outgoing)
        #expect(session.peer == Harness.caller)
        #expect(session.id == session.id.lowercased())
        #expect(UUID(uuidString: session.id) != nil)
        #expect(h.session?.id == session.id)
        #expect(h.manager.hasLiveCall)

        await h.until("去电已发出") { h.transport.startedCallIDs == [session.id] }
        #expect(h.transport.calls.prefix(2) == [.register, .startCall(number: Harness.caller, callID: session.id)])
        #expect(h.ui.reports.first == .outgoingStarted(session.id, Harness.caller))
        await h.until("向系统报告正在连接") { h.ui.reports.contains(.outgoingConnecting(session.id)) }

        h.transport.emit(.remoteRinging(callID: session.id))
        await h.until("对方振铃") { h.phase == .remoteRinging }

        h.transport.emit(.connected(callID: session.id))
        await h.until("通话中") { h.phase == .active }
        #expect(h.session?.connectedAt != nil)
        #expect(h.ui.reports.contains(.connected(session.id)))

        h.clock.advance(by: .seconds(65))
        #expect(h.session?.duration(at: Harness.baseDate.addingTimeInterval(65)) == 65)

        h.manager.hangUp()
        #expect(h.phase == .ended(.localHangUp))
        await h.until("transport.end") { h.transport.calls.contains(.end(session.id, .normal)) }
        #expect(h.ui.endedReports == [.ended(session.id, .localHangUp)])

        // 本机挂断后 SIP 的确认不会改变结果。
        h.transport.emit(.ended(callID: session.id, cause: .localRequest))
        await h.settle()
        #expect(h.phase == .ended(.localHangUp))
        #expect(h.ui.endedReports.count == 1)
    }

    @Test("紧急号码：不放行时提示（分模块所在地编号、其他地区），不建立 session", arguments: [
        ("110", EmergencyNumbers.Kind.domestic), ("120", .domestic), ("+86110", .domestic), ("0086 120", .domestic),
        ("12395", .domestic), ("021-110", .domestic),
        ("999", .foreign), ("995", .foreign), ("112", .foreign), ("911", .foreign),
    ])
    func emergency(number: String, kind: EmergencyNumbers.Kind) async {
        let h = Harness()
        #expect(throws: CallStartError.emergencyNumber(kind)) { try h.manager.startOutgoing(to: number) }
        #expect(h.session == nil)
        await h.settle()
        #expect(h.transport.calls.isEmpty)
    }

    @Test("紧急号码：用户坚持后照常经网关拨出", arguments: ["110", "+86 120", "999"])
    func emergencyOverridden(number: String) async throws {
        let h = Harness()
        let session = try h.manager.startOutgoing(to: number, allowing: .emergencyNumber)
        #expect(h.phase == .dialing)
        await h.until("去电已发出") { h.transport.startedCallIDs == [session.id] }
    }

    @Test("没有可拨的号码：硬拦，放行什么都没用", arguments: ["Apple", ""])
    func noDialableNumber(number: String) {
        let h = Harness()
        let all: CallStartOverrides = [.emergencyNumber, .likelyNotCallable, .modemOffline, .volteUnavailable]
        #expect(throws: CallStartError.noDialableNumber) { try h.manager.startOutgoing(to: number, allowing: all) }
        #expect(h.session == nil)
        #expect(!CallStartError.noDialableNumber.isOverridable)
    }

    @Test("推测打不通的号码（短信通道号）：先提示，坚持后照拨")
    func likelyNotCallable() async throws {
        let h = Harness()
        let number = "106980095588"
        #expect(throws: CallStartError.likelyNotCallable) { try h.manager.startOutgoing(to: number) }
        #expect(h.session == nil)
        let session = try h.manager.startOutgoing(to: number, allowing: .likelyNotCallable)
        await h.until("去电已发出") { h.transport.startedCallIDs == [session.id] }
    }

    @Test("模块离线 / 未注册 VoLTE 由注入的闭包判断：不放行时提示")
    func availability() {
        let h = Harness()
        h.availabilityBox.value = .modemOffline
        #expect(throws: CallStartError.modemOffline) { try h.manager.startOutgoing(to: Harness.caller) }
        // 放行了另一项不算数。
        #expect(throws: CallStartError.modemOffline) {
            try h.manager.startOutgoing(to: Harness.caller, allowing: .volteUnavailable)
        }
        h.availabilityBox.value = .volteUnavailable
        #expect(throws: CallStartError.volteUnavailable) { try h.manager.startOutgoing(to: Harness.caller) }
        #expect(h.session == nil)
        h.availabilityBox.value = .available
        #expect(throws: Never.self) { try h.manager.startOutgoing(to: Harness.caller) }
    }

    @Test("模块离线 / 未注册 VoLTE：坚持后照拨，结果以网关的实际返回为准", arguments: [
        (CallAvailability.modemOffline, CallStartOverrides.modemOffline),
        (.volteUnavailable, .volteUnavailable),
    ])
    func availabilityOverridden(availability: CallAvailability, override: CallStartOverrides) async throws {
        let h = Harness()
        h.availabilityBox.value = availability
        h.transport.startCallError = GatewayError.server(status: 503, code: "modem_offline", message: "模块不在线或 VoLTE 未注册")
        let session = try h.manager.startOutgoing(to: Harness.caller, allowing: override)
        await h.until("网关拒绝") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.failed(readableDescription(of: h.transport.startCallError!))))
        #expect(h.transport.calls.contains(.startCall(number: Harness.caller, callID: session.id)))
    }

    @Test("放行哪几项、哪些能放行")
    func overridability() {
        #expect(CallStartError.emergencyNumber(.domestic).override == .emergencyNumber)
        #expect(CallStartError.likelyNotCallable.override == .likelyNotCallable)
        #expect(CallStartError.modemOffline.override == .modemOffline)
        #expect(CallStartError.volteUnavailable.override == .volteUnavailable)
        #expect(!CallStartError.busy.isOverridable)
        #expect(!CallStartError.noDialableNumber.isOverridable)
    }

    @Test("多项同时不满足：逐项提示，每放行一项就到下一项")
    func overridesAccumulate() async throws {
        let h = Harness()
        h.availabilityBox.value = .modemOffline
        #expect(throws: CallStartError.emergencyNumber(.domestic)) { try h.manager.startOutgoing(to: "110") }
        #expect(throws: CallStartError.modemOffline) { try h.manager.startOutgoing(to: "110", allowing: .emergencyNumber) }
        let session = try h.manager.startOutgoing(to: "110", allowing: [.emergencyNumber, .modemOffline])
        await h.until("去电已发出") { h.transport.startedCallIDs == [session.id] }
    }

    @Test("CallAvailability 从模块状态推导")
    func availabilityFromStatus() {
        #expect(CallAvailability(ModemStatus(online: false, imsRegistered: true)) == .modemOffline)
        #expect(CallAvailability(ModemStatus(online: true, imsRegistered: false)) == .volteUnavailable)
        #expect(CallAvailability(ModemStatus(online: true, imsRegistered: true)) == .available)
    }

    @Test("已有通话时拨号：忙；上一通只是在显示已结束则可以拨")
    func busy() async throws {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        #expect(throws: CallStartError.busy) { try h.manager.startOutgoing(to: Harness.caller) }
        #expect(h.session?.id == "in-1")

        h.manager.decline()
        let session = try h.manager.startOutgoing(to: Harness.caller)
        #expect(h.session?.id == session.id)
        #expect(h.phase == .dialing)
    }

    @Test("拨号中挂断 = 取消")
    func cancelWhileDialing() async throws {
        let h = Harness()
        let session = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("去电已发出") { h.transport.startedCallIDs == [session.id] }
        h.manager.hangUp()
        #expect(h.phase == .ended(.cancelled))
        await h.until("取消") { h.transport.calls.contains(.end(session.id, .normal)) }
        #expect(h.ui.endedReports == [.ended(session.id, .cancelled)])
    }

    @Test("对方振铃中挂断 = 取消")
    func cancelWhileRinging() async throws {
        let h = Harness()
        let session = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("去电已发出") { h.transport.startedCallIDs == [session.id] }
        h.transport.emit(.remoteRinging(callID: session.id))
        await h.until("对方振铃") { h.phase == .remoteRinging }
        h.manager.hangUp()
        #expect(h.phase == .ended(.cancelled))
        await h.until("取消") { h.transport.calls.contains(.end(session.id, .normal)) }
    }

    @Test("请求还在途时挂断：立刻经 transport 取消，返回后再收一次")
    func cancelWhileStartInFlight() async throws {
        let h = Harness()
        let gate = Gate()
        h.transport.startCallGate = gate
        let session = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("请求在途") { gate.waiterCount == 1 }
        h.manager.hangUp()
        #expect(h.phase == .ended(.cancelled))
        // 请求在途（通话通道还在连）时就要告诉 transport，它才能不再发出呼叫请求。
        await h.until("立刻取消") { h.transport.calls.contains(.end(session.id, .normal)) }
        gate.open()
        // 请求返回后再收一次：transport 已经发出了呼叫请求的话，这一次就是补的挂断（对已结束的通话是空操作）。
        await h.until("返回后再收一次") { h.transport.count { $0 == .end(session.id, .normal) } == 2 }
    }

    @Test("注册阶段挂断：不再发起去电")
    func cancelBeforeStart() async throws {
        let h = Harness()
        h.transport.registerErrors = [GatewayError.transport("blip")]
        let session = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("等重试") { h.clock.sleeperCount == 1 }
        h.manager.hangUp()
        h.clock.advance(by: .seconds(1))
        await h.settle()
        #expect(h.transport.startedCallIDs.isEmpty)
        #expect(!h.transport.calls.contains(.end(session.id, .normal)))
    }

    @Test("发起失败：失败结束")
    func startFails() async throws {
        let h = Harness()
        h.transport.startCallError = GatewayError.modemOffline
        try h.manager.startOutgoing(to: Harness.caller)
        await h.until("失败") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.failed("模块不在线")))
    }

    @Test("系统拒绝去电：失败结束，不发起 SIP 呼叫")
    func systemRefusesOutgoing() async throws {
        let h = Harness()
        h.ui.outgoingError = SystemRefused()
        try h.manager.startOutgoing(to: Harness.caller)
        await h.until("失败") { h.phase?.isEnded == true }
        guard case .ended(.failed)? = h.phase else {
            Issue.record("应以失败结束")
            return
        }
        #expect(h.transport.calls.isEmpty)
    }

    @Test("注册一直失败：失败结束")
    func registerFails() async throws {
        let h = Harness(configuration: .init(setupAttempts: 2))
        h.transport.registerErrors = Array(repeating: GatewayError.transport("down"), count: 3)
        try h.manager.startOutgoing(to: Harness.caller)
        await h.advance(by: .seconds(1))
        await h.until("失败") { h.phase?.isEnded == true }
        #expect(h.transport.registerCount == 2)
        #expect(h.transport.startedCallIDs.isEmpty)
    }

    @Test("接通前 SIP 结束：按原因区分", arguments: [
        (TransportEndCause.busy, CallEndReason.remoteBusy),
        (.declined, .noAnswer),
        (.noAnswer, .noAnswer),
        (.remoteHangUp, .noAnswer),
        (.failed("488"), .failed("488")),
    ])
    func endedBeforeConnect(cause: TransportEndCause, expected: CallEndReason) async throws {
        let h = Harness()
        let session = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("去电已发出") { h.transport.startedCallIDs == [session.id] }
        h.transport.emit(.ended(callID: session.id, cause: cause))
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(expected))
    }

    @Test("通话中对方挂断")
    func remoteHangUp() async throws {
        let h = Harness()
        let callID = try await h.activeOutgoing()
        h.transport.emit(.ended(callID: callID, cause: .remoteHangUp))
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.remoteHangUp))
        #expect(h.session?.endedAt != nil)
    }

    @Test("网关报告去电结束（对方忙）")
    func gatewayReportsBusy() async throws {
        let h = Harness()
        let session = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("去电已发出") { h.transport.startedCallIDs == [session.id] }
        let record = CallRecord(
            id: session.id, peer: Harness.caller, direction: .outgoing,
            startTimestamp: h.nowMs, endTimestamp: h.nowMs, result: .busy
        )
        h.source.send(.call(record))
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.remoteBusy))
    }

    @Test("别的 callID 的事件不影响当前去电")
    func foreignEventsIgnored() async throws {
        let h = Harness()
        let session = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("去电已发出") { h.transport.startedCallIDs == [session.id] }
        h.transport.emit(.remoteRinging(callID: "other"))
        h.transport.emit(.connected(callID: "other"))
        h.transport.emit(.ended(callID: "other", cause: .remoteHangUp))
        await h.settle()
        #expect(h.phase == .dialing)
    }
}
