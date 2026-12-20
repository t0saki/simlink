import Foundation
import Testing
@testable import SimlinkCalls

/// 一套接好假依赖的 `CallManager`。时间全部由 `TestClock` 驱动，墙上时间也从它推出来。
@MainActor
final class Harness {
    final class AvailabilityBox {
        var value: CallAvailability = .available
    }

    nonisolated static let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
    nonisolated static let caller: PeerID = "+8613800138000"

    let client = FakeGatewayClient()
    let source = FakeEventSource()
    let transport = FakeTransport()
    let ui = FakeSystemUI()
    let audio = FakeAudioRoute()
    let clock = TestClock()
    let availabilityBox = AvailabilityBox()
    let manager: CallManager

    init(configuration: CallManager.Configuration = .init()) {
        let clock = self.clock
        let box = availabilityBox
        manager = CallManager(
            client: client,
            events: source,
            transport: transport,
            systemUI: ui,
            audioRoute: audio,
            clock: clock,
            now: { Harness.baseDate.addingTimeInterval(clock.elapsed.seconds) },
            configuration: configuration,
            availability: { box.value }
        )
    }

    var nowMs: Int64 { Harness.baseDate.addingTimeInterval(clock.elapsed.seconds).millisecondsSince1970 }
    var session: CallSession? { manager.current }
    var phase: CallPhase? { manager.current?.phase }

    // MARK: - 推进

    /// 让已排队的主线程任务和假依赖的回调跑完。只用于断言"某事没有发生"。
    func settle() async {
        for _ in 0..<300 { await Task.yield() }
    }

    /// 反复让出直到条件成立；不涉及真实时间。
    func until(
        _ description: String = "",
        sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () -> Bool
    ) async {
        for _ in 0..<20_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("等待的条件没有成立：\(description)", sourceLocation: sourceLocation)
    }

    /// 等挂起的 sleep 数到达 `count` 再推进时间，确保推进时对方已经在睡。
    func advance(
        by duration: Duration,
        expectingSleepers count: Int = 1,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        await until("sleeper 数 >= \(count)", sourceLocation: sourceLocation) { self.clock.sleeperCount >= count }
        clock.advance(by: duration)
        await settle()
    }

    // MARK: - 场景

    @discardableResult
    func reportIncoming(_ callID: String = "in-1", from peer: PeerID = Harness.caller, age: Duration = .zero) async
        -> IncomingCallOutcome
    {
        let start = nowMs - Int64(age.seconds * 1000)
        return await manager.reportIncoming(callID: callID, from: peer, startTimestamp: start)
    }

    /// 报告来电并等到 callReady 返回 ringing、开始等 INVITE。
    func ringingAwaitingInvite(_ callID: String = "in-1") async {
        await reportIncoming(callID)
        await until("开始等 INVITE") { self.clock.sleeperCount == 1 }
    }

    /// 来电一路走到通话中。
    func activeIncoming(_ callID: String = "in-1") async {
        await ringingAwaitingInvite(callID)
        transport.emit(.incomingInvite(callID: callID))
        manager.answer()
        await until("接听已下发") { self.transport.calls.contains(.answer(callID)) }
        transport.emit(.connected(callID: callID))
        await until("通话中") { self.phase == .active }
    }

    /// 去电一路走到通话中，返回 callID。
    func activeOutgoing(to peer: PeerID = Harness.caller) async throws -> String {
        let session = try manager.startOutgoing(to: peer)
        await until("去电已发出") { self.transport.startedCallIDs.contains(session.id) }
        transport.emit(.remoteRinging(callID: session.id))
        transport.emit(.connected(callID: session.id))
        await until("通话中") { self.phase == .active }
        return session.id
    }

    func incomingRecord(_ callID: String, result: CallRecord.Result? = nil, peer: PeerID = Harness.caller)
        -> CallRecord
    {
        CallRecord(
            id: callID, peer: peer, direction: .incoming, startTimestamp: nowMs,
            endTimestamp: result == nil ? nil : nowMs, result: result
        )
    }
}

extension Duration {
    var seconds: Double {
        let (s, atto) = components
        return Double(s) + Double(atto) / 1e18
    }
}
