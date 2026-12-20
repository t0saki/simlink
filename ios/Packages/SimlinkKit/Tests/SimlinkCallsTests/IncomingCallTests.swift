import Foundation
import Testing
@testable import SimlinkCalls

/// 来电编排（简报第 5 节）的每条时序分支。
@MainActor
@Suite("来电")
struct IncomingCallTests {
    init() {
        // 断言按中文原文写：固定成简体中文，不受跑测试那台机器的语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    @Test("正常流程：报告 → 注册 → ready → INVITE → 接听 → 接通 → 对方挂断 → 延时清空")
    func happyPath() async {
        let h = Harness()
        let outcome = await h.reportIncoming("in-1")
        #expect(outcome == .reported)
        #expect(h.ui.reports.first == .incoming("in-1", Harness.caller))
        #expect(h.session?.peer == Harness.caller)
        #expect(h.session?.direction == .incoming)
        #expect(h.phase == .incomingRinging)
        #expect(h.manager.hasLiveCall)

        await h.until("callReady") { h.client.callReadyIDs == ["in-1"] }
        #expect(h.transport.calls.first == .register)

        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.settle()
        #expect(h.phase == .incomingRinging)
        #expect(!h.transport.calls.contains(.answer("in-1")))

        h.manager.answer()
        #expect(h.phase == .connecting)
        #expect(h.ui.reports.contains(.answering("in-1")))
        await h.until("接听") { h.transport.calls.contains(.answer("in-1")) }

        h.transport.emit(.connected(callID: "in-1"))
        await h.until("通话中") { h.phase == .active }
        #expect(h.session?.connectedAt != nil)
        #expect(h.ui.reports.contains(.connected("in-1")))

        h.transport.emit(.ended(callID: "in-1", cause: .remoteHangUp))
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.remoteHangUp))
        #expect(h.ui.endedReports == [.ended("in-1", .remoteHangUp)])
        #expect(!h.manager.hasLiveCall)

        // 等 INVITE 的计时在 INVITE 到达时就取消了，现在只剩延时清空这一个。
        await h.advance(by: .milliseconds(1499))
        #expect(h.session != nil)
        h.clock.advance(by: .milliseconds(1))
        await h.until("清空") { h.session == nil }
    }

    @Test("ready 返回 ended：立刻结束，按结果区分未接 / 在别处已处理", arguments: [
        (CallRecord.Result?.none, CallEndReason.missed),
        (.missed, .missed),
        (.cancelled, .missed),
        (.answered, .answeredElsewhere),
        (.rejected, .answeredElsewhere),
    ])
    func callReadyEnded(result: CallRecord.Result?, expected: CallEndReason) async {
        let h = Harness()
        h.client.setCallReadyResults([.success(.ended(result))])
        await h.reportIncoming("in-1")
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(expected))
        #expect(h.ui.endedReports == [.ended("in-1", expected)])
        await h.until("延时清空开始计时") { h.clock.sleeperCount == 1 }
        await h.settle()
        #expect(h.clock.sleeperCount == 1, "只应有延时清空，不应再等 INVITE")
    }

    @Test("ringing 后 INVITE 一直没来：每 3 秒查一次，15 秒超时失败")
    func inviteTimeout() async {
        let h = Harness()
        h.client.setRecord(h.incomingRecord("in-1"))
        await h.ringingAwaitingInvite("in-1")

        for expectedLookups in 1...4 {
            await h.advance(by: .seconds(3))
            await h.until("第 \(expectedLookups) 次查询") { h.client.lookedUpIDs.count == expectedLookups }
            #expect(h.phase == .incomingRinging)
        }
        await h.advance(by: .seconds(3))
        await h.until("超时") { h.phase?.isEnded == true }
        guard case .ended(.failed)? = h.phase else {
            Issue.record("应以失败结束：\(String(describing: h.phase))")
            return
        }
        #expect(h.client.lookedUpIDs.count == 4, "到点直接超时，不再多查一次")
        #expect(h.clock.elapsed == .seconds(15))
    }

    @Test("超时和轮询间隔可配置")
    func configurableTimeout() async {
        let h = Harness(configuration: .init(inviteTimeout: .seconds(5), invitePollInterval: .seconds(2)))
        h.client.setRecord(h.incomingRecord("in-1"))
        await h.ringingAwaitingInvite("in-1")
        await h.advance(by: .seconds(2))
        await h.advance(by: .seconds(2))
        await h.until("两次查询") { h.client.lookedUpIDs.count == 2 }
        await h.advance(by: .seconds(1))
        await h.until("超时") { h.phase?.isEnded == true }
        #expect(h.client.lookedUpIDs.count == 2)
    }

    @Test("等 INVITE 期间兜底查询发现已结束：按服务端结果结束")
    func pollFindsEnded() async {
        let h = Harness()
        h.client.setRecord(h.incomingRecord("in-1"))
        await h.ringingAwaitingInvite("in-1")
        await h.advance(by: .seconds(3))
        await h.until("第一次查询") { h.client.lookedUpIDs.count == 1 }
        #expect(h.phase == .incomingRinging)

        h.client.setRecord(h.incomingRecord("in-1", result: .missed))
        await h.advance(by: .seconds(3))
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.missed))
    }

    @Test("兜底查询失败（网络）不影响继续等待")
    func pollFailureIgnored() async {
        let h = Harness()
        h.client.setLookupError(.transport("offline"))
        await h.ringingAwaitingInvite("in-1")
        await h.advance(by: .seconds(3))
        await h.until("查询") { h.client.lookedUpIDs.count == 1 }
        #expect(h.phase == .incomingRinging)
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("等待计时取消") { h.clock.sleeperCount == 0 }
        #expect(h.phase == .incomingRinging)
    }

    @Test("等 INVITE 期间查询 404（服务端已没有这通）：不等超时，按未接结束")
    func pollNotFoundEndsAsMissed() async {
        let h = Harness()
        // 没有 record：查询抛 404。
        await h.ringingAwaitingInvite("in-1")
        await h.advance(by: .seconds(3))
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.missed))
        #expect(h.client.lookedUpIDs == ["in-1"])
        #expect(h.ui.endedReports == [.ended("in-1", .missed)])
    }

    @Test("INVITE 之前点接听：显示正在接通，INVITE 一到自动接听")
    func answerBeforeInvite() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.manager.answer()
        #expect(h.phase == .connecting)
        await h.settle()
        #expect(!h.transport.calls.contains(.answer("in-1")))

        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("自动接听") { h.transport.calls.contains(.answer("in-1")) }
        #expect(h.phase == .connecting)
        #expect(h.transport.count { $0 == .answer("in-1") } == 1)

        h.transport.emit(.connected(callID: "in-1"))
        await h.until("通话中") { h.phase == .active }
    }

    @Test("INVITE 之前点了接听，INVITE 超时：失败结束")
    func answerBeforeInviteThenTimeout() async {
        let h = Harness()
        h.client.setRecord(h.incomingRecord("in-1"))
        await h.ringingAwaitingInvite("in-1")
        h.manager.answer()
        for _ in 0..<5 { await h.advance(by: .seconds(3)) }
        await h.until("结束") { h.phase?.isEnded == true }
        guard case .ended(.failed)? = h.phase else {
            Issue.record("应以失败结束")
            return
        }
        #expect(!h.transport.calls.contains(.answer("in-1")))
    }

    @Test("INVITE 之前拒接：调 rejectCall；迟到的 INVITE 被直接拒掉")
    func declineBeforeInvite() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.manager.decline()
        #expect(h.phase == .ended(.declined))
        await h.until("rejectCall") { h.client.rejectedIDs == ["in-1"] }
        #expect(h.ui.endedReports == [.ended("in-1", .declined)])

        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("拒掉迟到的 INVITE") { h.transport.calls.contains(.end("in-1", .declined)) }
        #expect(!h.transport.calls.contains(.answer("in-1")))
        #expect(h.phase == .ended(.declined))

        // 延时清空之后再来也一样被拒。
        await h.advance(by: .seconds(2))
        #expect(h.session == nil)
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("再次拒掉") { h.transport.count { $0 == .end("in-1", .declined) } == 2 }
        #expect(h.session == nil)
        #expect(h.ui.incomingReports.count == 1)
    }

    @Test("INVITE 之后拒接：走 transport.end，不调 rejectCall")
    func declineAfterInvite() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("等待计时取消") { h.clock.sleeperCount == 0 }
        h.manager.decline()
        await h.until("transport.end") { h.transport.calls.contains(.end("in-1", .declined)) }
        await h.settle()
        #expect(h.client.rejectedIDs.isEmpty)
        #expect(h.phase == .ended(.declined))
    }

    @Test("callReady 在途时 INVITE 先到：不再进入等 INVITE")
    func inviteDuringCallReady() async {
        let h = Harness()
        let gate = Gate()
        h.client.setCallReadyGate(gate)
        await h.reportIncoming("in-1")
        await h.until("callReady 在途") { gate.waiterCount == 1 }
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.settle()
        gate.open()
        await h.settle()
        #expect(h.clock.sleeperCount == 0)
        #expect(h.phase == .incomingRinging)
        h.manager.answer()
        await h.until("立即接听") { h.transport.calls.contains(.answer("in-1")) }
    }

    @Test("INVITE 比通知先到：用 INVITE 建 session、补查号码，随后的通知被去重")
    func inviteBeforeNotification() async {
        let h = Harness()
        h.client.setRecord(h.incomingRecord("in-1"))
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("session") { h.session != nil }
        #expect(h.ui.reports.first == .incoming("in-1", nil))
        await h.until("补上号码") { h.session?.peer == Harness.caller }
        #expect(h.ui.reports.contains(.peerUpdated("in-1", Harness.caller)))
        await h.settle()
        #expect(h.transport.registerCount == 0)
        #expect(h.client.callReadyIDs.isEmpty)

        let outcome = await h.reportIncoming("in-1")
        #expect(outcome == .duplicate)
        h.source.send(.call(h.incomingRecord("in-1")))
        await h.settle()
        #expect(h.ui.incomingReports.count == 1)

        h.manager.answer()
        await h.until("直接接听") { h.transport.calls.contains(.answer("in-1")) }
    }

    @Test("INVITE 先到、补查号码之前通知已到：号码由通知补上")
    func inviteFirstPeerFromNotification() async {
        let h = Harness()
        // 查询会失败（没有 record），号码只能来自通知。
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("session") { h.session != nil }
        #expect(h.session?.peer == nil)
        let outcome = await h.reportIncoming("in-1", from: "+8613911112222")
        #expect(outcome == .duplicate)
        #expect(h.session?.peer == "+8613911112222")
        #expect(h.ui.reports.contains(.peerUpdated("in-1", "+8613911112222")))
    }

    @Test("INVITE 先到、补查发现已结束：结束")
    func inviteFirstLookupEnded() async {
        let h = Harness()
        h.client.setRecord(h.incomingRecord("in-1", result: .missed))
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.missed))
    }

    @Test("过期的来电通知：仍向系统报告，然后立刻报告结束，不振铃")
    func staleNotification() async {
        let h = Harness()
        let outcome = await h.reportIncoming("in-1", age: .seconds(61))
        #expect(outcome == .expired)
        #expect(h.ui.reports == [.incoming("in-1", Harness.caller), .ended("in-1", .missed)])
        #expect(h.session == nil)
        await h.settle()
        #expect(h.transport.registerCount == 0)
        #expect(h.client.callReadyIDs.isEmpty)
        #expect(!h.manager.hasLiveCall)

        // 之后同一个 callID 的通知和 INVITE 都不再振铃。
        #expect(await h.reportIncoming("in-1") == .duplicate)
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("拒掉") { h.transport.calls.contains(.end("in-1", .declined)) }
    }

    @Test("过期阈值可配置；未超过阈值照常振铃")
    func staleThresholdConfigurable() async {
        let h = Harness(configuration: .init(staleIncomingThreshold: .seconds(10)))
        #expect(await h.reportIncoming("in-1", age: .seconds(9)) == .reported)
        h.manager.decline()
        #expect(await h.reportIncoming("in-2", age: .seconds(11)) == .expired)
    }

    @Test("注册失败：有限次重试后失败结束")
    func registerFailsAfterRetries() async {
        let h = Harness(configuration: .init(setupAttempts: 3, setupRetryDelay: .seconds(1)))
        h.transport.registerErrors = Array(repeating: GatewayError.transport("down"), count: 5)
        await h.reportIncoming("in-1")
        await h.advance(by: .seconds(1))
        await h.advance(by: .seconds(1))
        await h.until("失败") { h.phase?.isEnded == true }
        guard case .ended(.failed)? = h.phase else {
            Issue.record("应以失败结束")
            return
        }
        #expect(h.transport.registerCount == 3)
        #expect(h.client.callReadyIDs.isEmpty)
    }

    @Test("注册失败一次后成功：继续 callReady")
    func registerRecovers() async {
        let h = Harness()
        h.transport.registerErrors = [GatewayError.transport("blip")]
        await h.reportIncoming("in-1")
        await h.advance(by: .seconds(1))
        await h.until("callReady") { h.client.callReadyIDs == ["in-1"] }
        #expect(h.transport.registerCount == 2)
        #expect(h.phase == .incomingRinging)
    }

    @Test("callReady 网络错误：重试后成功")
    func callReadyRetries() async {
        let h = Harness()
        h.client.setCallReadyResults([.failure(.transport("timeout")), .success(.ringing)])
        await h.reportIncoming("in-1")
        await h.advance(by: .seconds(1))
        await h.until("第二次 callReady") { h.client.callReadyIDs.count == 2 }
        await h.until("开始等 INVITE") { h.clock.sleeperCount == 1 }
        #expect(h.phase == .incomingRinging)
    }

    @Test("callReady 一直失败：有限次后失败结束")
    func callReadyExhausted() async {
        let h = Harness(configuration: .init(setupAttempts: 2))
        h.client.setCallReadyResults(Array(repeating: .failure(.transport("timeout")), count: 5))
        await h.reportIncoming("in-1")
        await h.advance(by: .seconds(1))
        await h.until("失败") { h.phase?.isEnded == true }
        #expect(h.client.callReadyIDs.count == 2)
    }

    @Test("callReady 返回 404 / 409 call_ended：按已结束（未接）处理，不算失败，不重试", arguments: [
        GatewayError.server(status: 404, code: "not_found", message: "通话不存在"),
        GatewayError.server(status: 409, code: "call_ended", message: "通话已结束"),
    ])
    func callReadyGone(error: GatewayError) async {
        let h = Harness()
        h.client.setCallReadyResults([.failure(error)])
        await h.reportIncoming("in-1")
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.missed))
        #expect(h.ui.endedReports == [.ended("in-1", .missed)])
        #expect(h.client.callReadyIDs.count == 1)
        #expect(h.client.rejectedIDs.isEmpty)
    }

    @Test("callReady 不可重试的错误：立刻失败")
    func callReadyNonRetryable() async {
        let h = Harness()
        h.client.setCallReadyResults([.failure(.unauthorized)])
        await h.reportIncoming("in-1")
        await h.until("失败") { h.phase?.isEnded == true }
        #expect(h.client.callReadyIDs.count == 1)
    }

    @Test("重试等待期间用户拒接：不再继续")
    func declineDuringRetry() async {
        let h = Harness()
        h.transport.registerErrors = [GatewayError.transport("blip")]
        await h.reportIncoming("in-1")
        await h.until("等重试") { h.clock.sleeperCount == 1 }
        h.manager.decline()
        await h.until("rejectCall") { h.client.rejectedIDs == ["in-1"] }
        h.clock.advance(by: .seconds(1))
        await h.settle()
        #expect(h.transport.registerCount == 1)
        #expect(h.client.callReadyIDs.isEmpty)
    }

    @Test("系统拒绝报告来电：调 rejectCall，不建立 session")
    func systemRefuses() async {
        let h = Harness()
        h.ui.incomingError = SystemRefused()
        let outcome = await h.reportIncoming("in-1")
        #expect(outcome == .rejectedBySystem)
        #expect(h.session == nil)
        #expect(!h.manager.hasLiveCall)
        await h.until("rejectCall") { h.client.rejectedIDs == ["in-1"] }
        await h.settle()
        #expect(h.transport.registerCount == 0)
        #expect(h.ui.endedReports.isEmpty)
        #expect(await h.reportIncoming("in-1") == .duplicate)
    }

    @Test("系统按勿扰静默过滤来电：按未接让服务端 hangup，不调 reject，不建立 session")
    func systemFiltersSilently() async {
        let h = Harness()
        h.ui.incomingError = SystemCallUIError.filteredSilently
        let outcome = await h.reportIncoming("in-1")
        #expect(outcome == .rejectedBySystem)
        #expect(h.session == nil)
        #expect(!h.manager.hasLiveCall)
        await h.until("hangup") { h.client.hungUpIDs == ["in-1"] }
        await h.settle()
        #expect(h.client.rejectedIDs.isEmpty)
        #expect(h.client.callReadyIDs.isEmpty)
        #expect(h.transport.calls.isEmpty)
        #expect(await h.reportIncoming("in-1") == .duplicate)
    }

    @Test("INVITE 先到而系统拒绝：用 SIP 拒掉")
    func systemRefusesInviteFirst() async {
        let h = Harness()
        h.ui.incomingError = SystemRefused()
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("SIP 拒接") { h.transport.calls.contains(.end("in-1", .declined)) }
        #expect(h.session == nil)
        #expect(h.client.rejectedIDs.isEmpty)
    }

    @Test("报告给系统期间对方已挂断：补报结束，不显示")
    func endedWhileReporting() async {
        let h = Harness()
        let gate = Gate()
        h.ui.incomingGate = gate
        let task = Task { await h.reportIncoming("in-1") }
        await h.until("正在报告") { gate.waiterCount == 1 }
        #expect(h.session == nil)
        #expect(h.manager.hasLiveCall)

        h.source.send(.call(h.incomingRecord("in-1", result: .missed)))
        await h.settle()
        gate.open()
        #expect(await task.value == .reported)
        #expect(h.ui.endedReports == [.ended("in-1", .missed)])
        #expect(h.session == nil)
        #expect(!h.manager.hasLiveCall)
        #expect(h.transport.registerCount == 0)
    }

    @Test("按 callID 去重：重复通知、大小写不同、事件流重复都只振铃一次")
    func dedupe() async {
        let h = Harness()
        #expect(await h.reportIncoming("in-1") == .reported)
        #expect(await h.reportIncoming("in-1") == .duplicate)
        #expect(await h.reportIncoming("IN-1") == .duplicate)
        h.source.send(.call(h.incomingRecord("in-1")))
        await h.settle()
        #expect(h.ui.incomingReports.count == 1)
        #expect(h.client.callReadyIDs.count == 1)
    }

    @Test("事件流来电：等同 reportIncoming；结果非 nil 时结束当前通话")
    func gatewayEventDrivesIncoming() async {
        let h = Harness()
        h.source.send(.call(h.incomingRecord("in-1")))
        await h.until("振铃") { h.phase == .incomingRinging }
        await h.until("callReady") { h.client.callReadyIDs == ["in-1"] }

        h.source.send(.call(h.incomingRecord("in-1", result: .missed)))
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.missed))
    }

    @Test("事件流里已接通或已结束的来电记录不会触发振铃")
    func gatewayEventIgnoresNonRinging() async {
        let h = Harness()
        var answered = h.incomingRecord("in-1")
        answered.answerTimestamp = h.nowMs
        h.source.send(.call(answered))
        h.source.send(.call(h.incomingRecord("in-2", result: .missed)))
        var outgoing = h.incomingRecord("out-1")
        outgoing.direction = .outgoing
        h.source.send(.call(outgoing))
        await h.settle()
        #expect(h.session == nil)
        #expect(h.ui.reports.isEmpty)
    }

    @Test("通话中来第二通：rejectCall，不打断当前通话")
    func secondCallWhileBusy() async {
        let h = Harness()
        await h.activeIncoming("in-1")
        let outcome = await h.reportIncoming("in-2")
        #expect(outcome == .rejectedBusy)
        await h.until("拒掉第二通") { h.client.rejectedIDs == ["in-2"] }
        #expect(h.session?.id == "in-1")
        #expect(h.phase == .active)
        #expect(h.ui.incomingReports.count == 1)

        // 事件流再报同一通也不重复拒。
        h.source.send(.call(h.incomingRecord("in-2")))
        await h.settle()
        #expect(h.client.rejectedIDs == ["in-2"])
    }

    @Test("振铃中来第二通也被拒；通话中收到别的 INVITE 回 busy")
    func secondInviteWhileBusy() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        #expect(await h.reportIncoming("in-2") == .rejectedBusy)
        h.transport.emit(.incomingInvite(callID: "in-3"))
        await h.until("busy") { h.transport.calls.contains(.end("in-3", .busy)) }
        #expect(h.session?.id == "in-1")
        #expect(h.phase == .incomingRinging)
    }

    @Test("上一通正在显示已结束时来新电话：立即替换")
    func newCallDuringLinger() async {
        let h = Harness()
        await h.activeIncoming("in-1")
        h.manager.hangUp()
        #expect(h.phase == .ended(.localHangUp))
        #expect(await h.reportIncoming("in-2") == .reported)
        #expect(h.session?.id == "in-2")
        #expect(h.phase == .incomingRinging)
        // 旧的延时清空不能把新来电清掉。
        h.clock.advance(by: .seconds(2))
        await h.settle()
        #expect(h.session?.id == "in-2")
    }

    @Test("已点接听但还没接通时挂断：INVITE 前走 rejectCall")
    func hangUpWhileConnectingBeforeInvite() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.manager.answer()
        h.manager.hangUp()
        #expect(h.phase == .ended(.localHangUp))
        await h.until("rejectCall") { h.client.rejectedIDs == ["in-1"] }
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.until("拒掉迟到的 INVITE") { h.transport.calls.contains(.end("in-1", .declined)) }
        #expect(!h.transport.calls.contains(.answer("in-1")))
    }

    @Test("振铃中对方取消（SIP CANCEL）：未接")
    func remoteCancelBeforeAnswer() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.transport.emit(.incomingInvite(callID: "in-1"))
        h.transport.emit(.ended(callID: "in-1", cause: .remoteHangUp))
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.missed))
    }

    @Test("在别处接听（SIP completed elsewhere）")
    func completedElsewhere() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.transport.emit(.incomingInvite(callID: "in-1"))
        h.transport.emit(.ended(callID: "in-1", cause: .completedElsewhere))
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.answeredElsewhere))
    }

    @Test("接听失败：失败结束")
    func answerFails() async {
        let h = Harness()
        h.transport.answerError = GatewayError.transport("sip")
        await h.ringingAwaitingInvite("in-1")
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.settle()
        h.manager.answer()
        await h.until("结束") { h.phase?.isEnded == true }
        guard case .ended(.failed)? = h.phase else {
            Issue.record("应以失败结束")
            return
        }
    }

    @Test("已接听、媒体接通前对方挂断：未接")
    func remoteHangUpWhileConnecting() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.transport.emit(.incomingInvite(callID: "in-1"))
        await h.settle()
        h.manager.answer()
        await h.until("接听") { h.transport.calls.contains(.answer("in-1")) }
        h.transport.emit(.ended(callID: "in-1", cause: .remoteHangUp))
        await h.until("结束") { h.phase?.isEnded == true }
        #expect(h.phase == .ended(.missed))
    }

    @Test("系统界面的动作：接听和挂断")
    func systemActions() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.transport.emit(.incomingInvite(callID: "in-1"))
        h.ui.send(.answer(callID: "in-1"))
        await h.until("接听") { h.transport.calls.contains(.answer("in-1")) }
        #expect(h.phase == .connecting)
        #expect(!h.ui.reports.contains(.answering("in-1")), "系统发来的动作不回报")

        // 适配器回声：重复的接听被忽略。
        h.ui.send(.answer(callID: "in-1"))
        await h.settle()
        #expect(h.transport.count { $0 == .answer("in-1") } == 1)

        h.transport.emit(.connected(callID: "in-1"))
        await h.until("通话中") { h.phase == .active }
        h.ui.send(.end(callID: "in-1"))
        await h.until("挂断") { h.phase == .ended(.localHangUp) }
        await h.until("SIP 挂断") { h.transport.calls.contains(.end("in-1", .normal)) }
    }

    @Test("系统接听超时（INVITE 未到）：按失败结束，服务端 hangup 而不是 reject")
    func systemAnswerTimedOutBeforeInvite() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.ui.send(.answer(callID: "in-1"))
        await h.until("正在接通") { h.phase == .connecting }
        h.ui.send(.answerTimedOut(callID: "in-1"))
        await h.until("结束") { h.phase == .ended(.failed("接听超时")) }
        await h.until("hangup") { h.client.hungUpIDs == ["in-1"] }
        await h.settle()
        #expect(h.client.rejectedIDs.isEmpty)
        #expect(!h.transport.calls.contains { if case .end = $0 { true } else { false } })
        #expect(h.ui.endedReports == [.ended("in-1", .failed("接听超时"))])
    }

    @Test("系统接听超时（INVITE 已到）：先 hangup 再收本地 SIP；别的 callID 被忽略")
    func systemAnswerTimedOutAfterInvite() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.transport.emit(.incomingInvite(callID: "in-1"))
        h.ui.send(.answer(callID: "in-1"))
        await h.until("接听") { h.transport.calls.contains(.answer("in-1")) }
        h.ui.send(.answerTimedOut(callID: "other"))
        await h.settle()
        #expect(h.phase == .connecting)
        h.ui.send(.answerTimedOut(callID: "in-1"))
        await h.until("SIP 收掉") { h.transport.calls.contains(.end("in-1", .normal)) }
        #expect(h.client.hungUpIDs == ["in-1"])
        #expect(h.client.rejectedIDs.isEmpty)
        #expect(h.phase == .ended(.failed("接听超时")))
    }

    @Test("系统界面拒接振铃中的来电；别的 callID 的动作被忽略")
    func systemDecline() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.ui.send(.end(callID: "other"))
        h.ui.send(.answer(callID: "other"))
        await h.settle()
        #expect(h.phase == .incomingRinging)
        h.ui.send(.end(callID: "in-1"))
        await h.until("拒接") { h.phase == .ended(.declined) }
        await h.until("rejectCall") { h.client.rejectedIDs == ["in-1"] }
    }
}
