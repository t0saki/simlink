import Foundation
import Testing
@testable import SimlinkCalls

@MainActor
@Suite("通话中操作与生命周期")
struct CallControlTests {
    @Test("静音：更新状态、下发到 SIP、通知系统界面；重复设置是空操作")
    func mute() async {
        let h = Harness()
        await h.activeIncoming("in-1")
        h.manager.setMuted(true)
        #expect(h.session?.isMuted == true)
        #expect(h.transport.calls.contains(.setMuted(true, "in-1")))
        #expect(h.ui.reports.contains(.muted("in-1", true)))
        h.manager.setMuted(true)
        #expect(h.transport.count { $0 == .setMuted(true, "in-1") } == 1)

        h.ui.send(.setMuted(callID: "in-1", isMuted: false))
        await h.until("系统取消静音") { h.session?.isMuted == false }
        #expect(h.transport.calls.contains(.setMuted(false, "in-1")))
        #expect(!h.ui.reports.contains(.muted("in-1", false)), "系统发来的动作不回报")
    }

    @Test("接听前静音：记住状态，接听后下发")
    func muteBeforeAnswer() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.manager.setMuted(true)
        #expect(h.session?.isMuted == true)
        #expect(!h.transport.calls.contains(.setMuted(true, "in-1")))
        h.transport.emit(.incomingInvite(callID: "in-1"))
        h.manager.answer()
        await h.until("接听后下发静音") { h.transport.calls.contains(.setMuted(true, "in-1")) }
        let answerIndex = h.transport.calls.firstIndex(of: .answer("in-1"))
        let muteIndex = h.transport.calls.firstIndex(of: .setMuted(true, "in-1"))
        #expect(answerIndex! < muteIndex!)
    }

    @Test("扬声器：切换路由；失败时保持原状态；结束时复位路由")
    func speaker() async throws {
        let h = Harness()
        _ = try await h.activeOutgoing()
        h.manager.setSpeaker(true)
        #expect(h.session?.isSpeakerOn == true)
        #expect(h.audio.history == [true])

        h.audio.shouldFail = true
        h.manager.setSpeaker(false)
        #expect(h.session?.isSpeakerOn == true)
        h.audio.shouldFail = false

        h.manager.hangUp()
        #expect(h.audio.history == [true, false])
    }

    @Test("外部切换路由：只更新界面状态，不回调路由控制；没有未结束的通话时是空操作")
    func externalRouteChange() async throws {
        let h = Harness()
        h.manager.audioRouteDidChange(isSpeakerOn: true)
        #expect(h.session == nil)

        _ = try await h.activeOutgoing()
        h.manager.audioRouteDidChange(isSpeakerOn: true)
        #expect(h.session?.isSpeakerOn == true)
        h.manager.audioRouteDidChange(isSpeakerOn: false)
        #expect(h.session?.isSpeakerOn == false)
        #expect(h.audio.history.isEmpty, "路由已经变了，不应再设一遍")

        h.manager.audioRouteDidChange(isSpeakerOn: true)
        h.manager.hangUp()
        let ended = h.session
        h.manager.audioRouteDidChange(isSpeakerOn: false)
        #expect(h.session == ended, "已结束的通话不再跟着路由变")
        #expect(h.session?.isSpeakerOn == true)
    }

    @Test("DTMF：只接受 0-9 * #，只在通话中，按顺序发出并累积")
    func dtmf() async throws {
        let h = Harness()
        #expect(!h.manager.sendDTMF("1"), "没有通话")

        let session = try h.manager.startOutgoing(to: Harness.caller)
        #expect(!h.manager.sendDTMF("1"), "还没接通")
        await h.until("去电已发出") { h.transport.startedCallIDs == [session.id] }
        h.transport.emit(.connected(callID: session.id))
        await h.until("通话中") { h.phase == .active }

        for invalid in ["", "A", "1a", "12 3", "+", "１"] {
            #expect(!h.manager.sendDTMF(invalid), "\(invalid) 不应被接受")
        }
        #expect(h.manager.sendDTMF("1"))
        #expect(h.manager.sendDTMF("23"))
        #expect(h.manager.sendDTMF("*#"))
        #expect(h.session?.dtmfDigits == "123*#")
        await h.until("全部发出") { h.transport.count { if case .dtmf = $0 { true } else { false } } == 3 }
        let sent = h.transport.calls.compactMap { if case .dtmf(let d, _) = $0 { d } else { nil } }
        #expect(sent == ["1", "23", "*#"])

        h.ui.send(.playDTMF(callID: session.id, digits: "0"))
        await h.until("系统键盘") { h.session?.dtmfDigits == "123*#0" }
    }

    @Test("结束后 session 默认保留 1.5 秒再清空")
    func lingerDefault() async {
        let h = Harness()
        await h.ringingAwaitingInvite("in-1")
        h.manager.decline()
        await h.advance(by: .milliseconds(1400))
        #expect(h.phase == .ended(.declined))
        h.clock.advance(by: .milliseconds(100))
        await h.until("清空") { h.session == nil }
    }

    @Test("保留时长可配置")
    func lingerConfigurable() async {
        let h = Harness(configuration: .init(endedSessionLinger: .seconds(5)))
        await h.ringingAwaitingInvite("in-1")
        h.manager.decline()
        await h.advance(by: .seconds(4))
        #expect(h.session != nil)
        h.clock.advance(by: .seconds(1))
        await h.until("清空") { h.session == nil }
    }

    @Test("任何阶段调用任何操作都不崩、不进入非法状态")
    func reentrancy() async throws {
        let h = Harness()
        func hammer() {
            h.manager.answer()
            h.manager.decline()
            h.manager.setMuted(true)
            h.manager.setMuted(false)
            h.manager.setSpeaker(true)
            h.manager.setSpeaker(false)
            _ = h.manager.sendDTMF("1")
            h.manager.hangUp()
            h.manager.hangUp()
            h.manager.answer()
        }

        // 空闲
        hammer()
        #expect(h.session == nil)

        // 已结束后：全部是空操作
        await h.activeIncoming("in-1")
        h.manager.hangUp()
        let ended = h.session
        hammer()
        #expect(h.session == ended)
        await h.settle()
        #expect(h.transport.count { $0 == .end("in-1", .normal) } == 1)
        #expect(h.ui.endedReports.count == 1)

        // 去电不能被"接听"
        await h.advance(by: .seconds(2))
        let session = try h.manager.startOutgoing(to: Harness.caller)
        h.manager.answer()
        h.manager.decline()
        #expect(h.phase == .dialing)
        hammer()
        #expect(h.phase == .ended(.cancelled))

        // 迟到的事件不改变已结束的通话
        h.transport.emit(.connected(callID: session.id))
        h.transport.emit(.remoteRinging(callID: session.id))
        h.transport.emit(.ended(callID: session.id, cause: .remoteHangUp))
        await h.settle()
        #expect(h.phase == .ended(.cancelled))
        #expect(h.ui.endedReports.count == 2)
    }

    @Test("注册状态镜像 transport 事件；有通话时不注销")
    func registrationHooks() async {
        let h = Harness()
        h.transport.emit(.registrationChanged(.registered))
        await h.until("已注册") { h.manager.registrationState == .registered }

        #expect(await h.manager.unregisterIfIdle())
        #expect(h.transport.calls.last == .unregister)

        await h.ringingAwaitingInvite("in-1")
        #expect(await h.manager.unregisterIfIdle() == false)
        #expect(h.transport.count { $0 == .unregister } == 1)

        h.manager.decline()
        #expect(await h.manager.unregisterIfIdle())

        try? await h.manager.ensureRegistered()
        #expect(h.transport.calls.last == .register)
    }

    @Test("onCallEnded 每通已显示的电话恰好调用一次")
    func onCallEnded() async {
        let h = Harness()
        final class Sink { var sessions: [CallSession] = [] }
        let sink = Sink()
        h.manager.onCallEnded = { sink.sessions.append($0) }
        await h.activeIncoming("in-1")
        h.transport.emit(.ended(callID: "in-1", cause: .remoteHangUp))
        await h.until("结束") { h.phase?.isEnded == true }
        h.manager.hangUp()
        await h.settle()
        #expect(sink.sessions.map(\.id) == ["in-1"])
        #expect(sink.sessions.first?.phase == .ended(.remoteHangUp))

        // 系统拒绝、过期的来电没有显示过，不回调。
        h.ui.incomingError = SystemRefused()
        await h.reportIncoming("in-2")
        h.ui.incomingError = nil
        await h.reportIncoming("in-3", age: .seconds(120))
        #expect(sink.sessions.count == 1)
    }

    @Test("音频会话激活转给 SIP 栈和音频路由")
    func audioSession() async {
        let h = Harness()
        h.ui.send(.audioSessionActivated)
        h.ui.send(.audioSessionDeactivated)
        await h.until("转发") { h.transport.calls == [.audioSession(true), .audioSession(false)] }
        #expect(h.audio.audioSessionHistory == [true, false])
    }
}
