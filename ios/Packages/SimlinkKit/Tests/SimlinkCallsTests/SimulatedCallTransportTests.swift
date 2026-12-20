import Foundation
import Testing
@testable import SimlinkCalls

@MainActor
@Suite("SimulatedCallTransport")
struct SimulatedCallTransportTests {
    init() {
        // 断言按中文原文写：固定成简体中文，不受跑测试那台机器的语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    /// 收集 transport 的事件，供断言。
    @MainActor
    final class Recorder {
        let signaling = FakeMockSIPSignaling()
        let source = FakeEventSource()
        let transport: SimulatedCallTransport
        private(set) var events: [CallTransportEvent] = []
        private var task: Task<Void, Never>?

        init() {
            transport = SimulatedCallTransport(signaling: signaling, events: source)
            let stream = transport.events
            task = Task { [weak self] in
                for await event in stream { self?.events.append(event) }
            }
        }

        deinit { task?.cancel() }

        func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
            for _ in 0..<20_000 {
                if condition() { return }
                await Task.yield()
            }
            Issue.record("等待的条件没有成立", sourceLocation: sourceLocation)
        }

        func settle() async {
            for _ in 0..<300 { await Task.yield() }
        }
    }

    @Test("mock SIP 事件映射为 transport 事件")
    func eventMapping() async {
        let r = Recorder()
        r.source.send(.mockSIP(.invite(callID: "IN-1")))
        r.source.send(.mockSIP(.ringing(callID: "out-1")))
        r.source.send(.mockSIP(.answered(callID: "out-1")))
        r.source.send(.mockSIP(.ended(callID: "out-1", result: .answered)))
        r.source.send(.mockSIP(.ended(callID: "x-busy", result: .busy)))
        r.source.send(.mockSIP(.ended(callID: "x-rej", result: .rejected)))
        r.source.send(.mockSIP(.ended(callID: "x-miss", result: .missed)))
        r.source.send(.mockSIP(.ended(callID: "x-nil", result: nil)))
        r.source.send(.mockSIP(.ended(callID: "x-fail", result: .failed)))
        // 不相关的网关事件被忽略。
        r.source.send(.syncHint(seq: 3))
        await r.until { r.events.count == 9 }
        #expect(r.events == [
            .incomingInvite(callID: "in-1"),
            .remoteRinging(callID: "out-1"),
            .connected(callID: "out-1"),
            .ended(callID: "out-1", cause: .remoteHangUp),
            .ended(callID: "x-busy", cause: .busy),
            .ended(callID: "x-rej", cause: .declined),
            .ended(callID: "x-miss", cause: .noAnswer),
            .ended(callID: "x-nil", cause: .remoteHangUp),
            .ended(callID: "x-fail", cause: .failed("对端返回失败")),
        ])
    }

    @Test("重复的 answered / ended 只报一次；结束后的事件被忽略")
    func dedupe() async {
        let r = Recorder()
        r.source.send(.mockSIP(.answered(callID: "c")))
        r.source.send(.mockSIP(.answered(callID: "c")))
        r.source.send(.mockSIP(.ended(callID: "c", result: nil)))
        r.source.send(.mockSIP(.ended(callID: "c", result: nil)))
        r.source.send(.mockSIP(.ringing(callID: "c")))
        r.source.send(.mockSIP(.invite(callID: "c")))
        await r.settle()
        #expect(r.events == [.connected(callID: "c"), .ended(callID: "c", cause: .remoteHangUp)])
    }

    @Test("去电、接听、挂断、DTMF 走 mock 接口")
    func commands() async throws {
        let r = Recorder()
        try await r.transport.startCall(to: "+8613800138000", callID: "OUT-1")
        try await r.transport.sendDTMF("1#", callID: "out-1")
        try await r.transport.answer(callID: "in-1")
        try await r.transport.end(callID: "out-1", reason: .normal)
        #expect(r.signaling.calls == [
            .dial("+8613800138000", "out-1"),
            .dtmf("out-1", "1#"),
            .answer("in-1"),
            .hangup("out-1"),
        ])
        // 接听后本地确认接通；mock 随后的 answered 不重复。
        await r.until { r.events == [.connected(callID: "in-1")] }
        r.source.send(.mockSIP(.answered(callID: "in-1")))
        // 本机挂断的通话，mock 随后的 ended 不再转发。
        r.source.send(.mockSIP(.ended(callID: "out-1", result: .cancelled)))
        await r.settle()
        #expect(r.events == [.connected(callID: "in-1")])
    }

    @Test("mock 拨号直接返回结果（比如对方忙）：转成结束事件")
    func dialImmediateResult() async throws {
        let r = Recorder()
        r.signaling.setDialResult(.busy)
        try await r.transport.startCall(to: "10086", callID: "out-1")
        await r.until { r.events == [.ended(callID: "out-1", cause: .busy)] }
    }

    @Test("注册是空操作、立即成功；静音只记状态")
    func registrationAndMute() async throws {
        let r = Recorder()
        try await r.transport.register()
        try await r.transport.register()
        #expect(r.transport.registrationState == .registered)
        await r.transport.unregister()
        #expect(r.transport.registrationState == .unregistered)
        await r.until { r.events == [.registrationChanged(.registered), .registrationChanged(.unregistered)] }

        r.transport.setMuted(true, callID: "c")
        #expect(r.transport.mutedCallIDs == ["c"])
        r.transport.setMuted(false, callID: "c")
        #expect(r.transport.mutedCallIDs.isEmpty)
        #expect(r.signaling.calls.isEmpty)
    }

    @Test("接上 CallManager 走完一通来电和一通去电")
    func endToEndWithManager() async throws {
        let signaling = FakeMockSIPSignaling()
        let source = FakeEventSource()
        let client = FakeGatewayClient()
        let clock = TestClock()
        let transport = SimulatedCallTransport(signaling: signaling, events: source)
        let manager = CallManager(
            client: client, events: source, transport: transport,
            systemUI: InAppCallUI(), audioRoute: NoopAudioRoute(), clock: clock,
            now: { Harness.baseDate }
        )
        let r = Recorder()  // 只借用 until
        let record = CallRecord(
            id: "in-1", peer: Harness.caller, direction: .incoming,
            startTimestamp: Harness.baseDate.millisecondsSince1970
        )

        // 来电：事件流通知 → ready → mock 发 INVITE → 接听 → 对方挂断
        source.send(.call(record))
        await r.until { manager.current?.phase == .incomingRinging }
        await r.until { client.callReadyIDs == ["in-1"] }
        await r.until { manager.registrationState == .registered }
        source.send(.mockSIP(.invite(callID: "in-1")))
        await r.settle()
        manager.answer()
        await r.until { manager.current?.phase == .active }
        #expect(signaling.calls == [.answer("in-1")])
        source.send(.mockSIP(.ended(callID: "in-1", result: .answered)))
        await r.until { manager.current?.phase == .ended(.remoteHangUp) }

        // 去电：拨号 → 振铃 → 接通 → 按键 → 本机挂断
        let session = try manager.startOutgoing(to: "10086")
        await r.until { signaling.calls.contains(.dial("10086", session.id)) }
        source.send(.mockSIP(.ringing(callID: session.id)))
        await r.until { manager.current?.phase == .remoteRinging }
        source.send(.mockSIP(.answered(callID: session.id)))
        await r.until { manager.current?.phase == .active }
        manager.sendDTMF("1")
        await r.until { signaling.calls.contains(.dtmf(session.id, "1")) }
        manager.hangUp()
        await r.until { signaling.calls.contains(.hangup(session.id)) }
        #expect(manager.current?.phase == .ended(.localHangUp))
    }
}
