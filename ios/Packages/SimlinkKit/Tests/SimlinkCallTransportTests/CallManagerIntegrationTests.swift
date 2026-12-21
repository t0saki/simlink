import Foundation
import Testing
@testable import SimlinkCallTransport
import SimlinkCalls
import SimlinkCore
import SimlinkMedia

/// `CallManager` + `GatewayCallTransport` + 假 home：整条通话编排（api.md 6.1、6.3）走一遍。
@MainActor
@Suite("CallManager 接通话通道")
struct CallManagerIntegrationTests {
    init() {
        AppLanguage.pin(.simplifiedChinese)
    }

    typealias H = ChannelHarness

    @Test("来电：attach 之前点接听 → 通道对上后发 answer → 立刻 reportAnswerSent → 激活音频 → active → 本机挂断")
    func incomingAnsweredBeforeAttach() async throws {
        let h = ChannelHarness(collectEvents: false)
        let ui = RecordingCallUI()
        let manager = Self.manager(h, ui: ui)
        let id = H.incomingID

        let outcome = await manager.reportIncoming(
            callID: id, from: H.number, startTimestamp: Date().millisecondsSince1970
        )
        #expect(outcome == .reported)
        let home = await h.home(0)
        // ready 和 attach 并行：通道已经在连了。
        await waitUntil("ready") { h.fallback.readyIDs == [id] }

        manager.answer()
        #expect(manager.current?.phase == .connecting)
        try await home.accept()
        #expect(home.controlTypes == ["attach"], "通道对上之前不能发 answer")
        home.state("ringing", callID: id)
        await home.waitFor(control: "answer")
        await waitUntil("reportAnswerSent") { ui.answerSent == [id] }
        #expect(manager.current?.phase == .connecting, "还没接通")
        #expect(!ui.connected.contains(id))

        // 系统随即激活音频会话：引擎启动，开始发上行。
        ui.send(.audioSessionActivated)
        await waitUntil("引擎启动") { h.drain(id); return h.engine.isRunning }
        home.state("active", callID: id)
        await waitUntil("接通") { manager.current?.phase == .active }
        #expect(ui.connected == [id])
        for seq in 0..<5 {
            home.sendAudio(seq: UInt32(seq))
            h.tickEngine(frames: 1, callID: id)
        }
        #expect(home.audio.count >= 4)

        manager.hangUp()
        await home.waitFor(control: "hangup")
        #expect(home.controls.last?["reason"] as? String == "normal")
        #expect(manager.current?.phase == .ended(.localHangUp))
        home.state("ended", callID: id, result: "answered")
        await waitUntil("link 收尾") { h.link(id) == nil }
        #expect(!h.engine.isRunning)
    }

    @Test("来电在别处接了：按已在别处处理结束")
    func incomingAnsweredElsewhere() async throws {
        let h = ChannelHarness(collectEvents: false)
        let ui = RecordingCallUI()
        let manager = Self.manager(h, ui: ui)
        let id = H.incomingID
        await manager.reportIncoming(callID: id, from: H.number, startTimestamp: Date().millisecondsSince1970)
        let home = await h.home(0)
        try await home.accept()
        home.state("ringing", callID: id)
        home.state("ended", callID: id, result: "answered_elsewhere")
        await waitUntil("结束") { manager.current?.phase == .ended(.answeredElsewhere) }
    }

    @Test("去电：dial → alerting → active → 对方挂断")
    func outgoing() async throws {
        let h = ChannelHarness(collectEvents: false)
        let ui = RecordingCallUI()
        let manager = Self.manager(h, ui: ui)
        let session = try manager.startOutgoing(to: H.number)
        let home = await h.home(0)
        try await home.accept()
        #expect(home.controls.first?["t"] as? String == "dial")
        #expect(home.controls.first?["call_id"] as? String == session.id)
        await waitUntil("reportOutgoingConnecting") { ui.outgoingConnecting == [session.id] }

        home.state("dialing", callID: session.id)
        home.state("alerting", callID: session.id)
        await waitUntil("对方振铃") { manager.current?.phase == .remoteRinging }
        home.state("active", callID: session.id)
        await waitUntil("接通") { manager.current?.phase == .active }
        home.state("ended", callID: session.id, result: "answered")
        await waitUntil("对方挂断") { manager.current?.phase == .ended(.remoteHangUp) }
    }

    @Test("去电对方忙")
    func outgoingBusy() async throws {
        let h = ChannelHarness(collectEvents: false)
        let manager = Self.manager(h, ui: RecordingCallUI())
        let session = try manager.startOutgoing(to: H.number)
        let home = await h.home(0)
        try await home.accept()
        home.state("dialing", callID: session.id)
        home.state("ended", callID: session.id, result: "busy")
        await waitUntil("对方忙") { manager.current?.phase == .ended(.remoteBusy) }
    }

    @Test("去电在通道握手期间取消：之后握手完成也不会发出 dial，不再重连")
    func outgoingCancelledDuringHandshake() async throws {
        let h = ChannelHarness(collectEvents: false)
        let manager = Self.manager(h, ui: RecordingCallUI())
        let session = try manager.startOutgoing(to: H.number)
        let home = await h.home(0)
        await home.openHoldingHandshake()

        manager.hangUp()
        #expect(manager.current?.phase == .ended(.cancelled))
        await waitUntil("通道关掉") { home.socket.isClosed }

        // home 这时才回握手应答：连接已经关了，app 收不到，也就不会发 dial。
        try home.finishHandshake()
        await h.settle()
        #expect(!home.controlTypes.contains("dial"))
        h.advance(by: .seconds(30))
        await h.settle()
        #expect(h.factory.sockets.count == 1, "取消之后不再重连")
        #expect(h.link(session.id) == nil)
    }

    private static func manager(_ h: ChannelHarness, ui: RecordingCallUI) -> CallManager {
        CallManager(
            client: h.fallback, events: SilentEventSource(), transport: h.transport, systemUI: ui,
            audioRoute: NoopAudioRoute(),
            // 等 INVITE 期间的兜底查询用不到：拉长间隔，免得真实时间里去调假客户端。
            configuration: .init(invitePollInterval: .seconds(60))
        )
    }
}

// MARK: - 假依赖

final class SilentEventSource: GatewayEventSource {
    func subscribe() -> AsyncStream<GatewayEvent> {
        AsyncStream { _ in }
    }
}

@MainActor
final class RecordingCallUI: SystemCallUI {
    let actions: AsyncStream<SystemCallAction>
    private let continuation: AsyncStream<SystemCallAction>.Continuation
    private(set) var answerSent: [String] = []
    private(set) var connected: [String] = []
    private(set) var outgoingConnecting: [String] = []
    private(set) var ended: [String] = []

    init() {
        (actions, continuation) = AsyncStream.makeStream()
    }

    func send(_ action: SystemCallAction) { continuation.yield(action) }

    func reportIncoming(callID: String, peer: PeerID?) async throws {}
    func reportPeerUpdated(callID: String, peer: PeerID) {}
    func reportOutgoingStarted(callID: String, peer: PeerID) async throws {}
    func reportOutgoingConnecting(callID: String) { outgoingConnecting.append(callID) }
    func reportConnected(callID: String) { connected.append(callID) }
    func reportAnswering(callID: String) {}
    func reportAnswerSent(callID: String) { answerSent.append(callID) }
    func reportMuted(callID: String, isMuted: Bool) {}
    func reportEnded(callID: String, reason: CallEndReason) { ended.append(callID) }
}
