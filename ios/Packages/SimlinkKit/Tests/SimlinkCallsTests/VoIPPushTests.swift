import Foundation
import Testing
@testable import SimlinkCalls

// MARK: - 假 CallKit

/// 同时扮演 `SystemCallUI` 和 `IncomingCallPreReporting`，按真实适配器的口径记录：
/// 预报告之后同一 callID 的 `reportIncoming` 是认领，不是第二次报告。
@MainActor
final class FakeCallKit: SystemCallUI, IncomingCallPreReporting {
    enum Event: Hashable {
        case preReported(String, PeerID?)
        case reported(String, PeerID?)
        case claimed(String)
        case reportedAndEnded(String, PeerID?, CallEndReason)
        case ended(String, CallEndReason)
    }

    let actions: AsyncStream<SystemCallAction>
    private let continuation: AsyncStream<SystemCallAction>.Continuation
    private(set) var events: [Event] = []
    /// 系统里还没结束的通话（含预报告）。
    private(set) var live: Set<String> = []
    private(set) var unclaimed: Set<String> = []

    init() {
        (actions, continuation) = AsyncStream.makeStream()
    }

    /// 这通是否已经向系统报告过（含预报告、报告后立即结束）。
    func didReport(_ callID: String) -> Bool {
        events.contains { event in
            switch event {
            case .preReported(let id, _), .reported(let id, _), .reportedAndEnded(let id, _, _): id == callID
            default: false
            }
        }
    }

    // IncomingCallPreReporting

    func hasCall(callID: String) -> Bool { live.contains(callID) }

    func preReportIncoming(callID: String, peer: PeerID?) {
        events.append(.preReported(callID, peer))
        live.insert(callID)
        unclaimed.insert(callID)
    }

    func endUnclaimedPreReport(callID: String, reason: CallEndReason) {
        guard unclaimed.remove(callID) != nil else { return }
        live.remove(callID)
        events.append(.ended(callID, reason))
    }

    func reportAndEnd(
        callID: String, peer: PeerID?, reason: CallEndReason, completion: @escaping @MainActor () -> Void
    ) {
        events.append(.reportedAndEnded(callID, peer, reason))
        completion()
    }

    // SystemCallUI

    func reportIncoming(callID: String, peer: PeerID?) async throws {
        if unclaimed.remove(callID) != nil {
            events.append(.claimed(callID))
            return
        }
        events.append(.reported(callID, peer))
        live.insert(callID)
    }

    func reportPeerUpdated(callID: String, peer: PeerID) {}
    func reportOutgoingStarted(callID: String, peer: PeerID) async throws { live.insert(callID) }
    func reportOutgoingConnecting(callID: String) {}
    func reportConnected(callID: String) {}
    func reportAnswering(callID: String) {}
    func reportMuted(callID: String, isMuted: Bool) {}

    func reportEnded(callID: String, reason: CallEndReason) {
        guard live.remove(callID) != nil else { return }
        unclaimed.remove(callID)
        events.append(.ended(callID, reason))
    }

    func releaseIncoming(callID: String) {
        endUnclaimedPreReport(callID: callID, reason: .missed)
    }
}

// MARK: - 夹具

@MainActor
final class PushHarness {
    nonisolated static let callID = "c26eaee3-2404-4c2c-be39-a44bc0f511a8"
    nonisolated static let otherID = "dc8ea890-9f25-46c2-bb8c-ee4b9e75f833"
    nonisolated static let generatedID = "00000000-0000-4000-8000-000000000001"

    let client = FakeGatewayClient()
    let source = FakeEventSource()
    let transport = FakeTransport()
    let kit = FakeCallKit()
    let clock = TestClock()
    let manager: CallManager
    var readiness: VoIPPushReadiness
    private(set) var completions = 0
    let coordinator: VoIPPushCoordinator

    init(readiness: VoIPPushReadiness = .ready) {
        self.readiness = readiness
        let clock = clock
        let manager = CallManager(
            client: client, events: source, transport: transport, systemUI: kit, audioRoute: NoopAudioRoute(),
            clock: clock, now: { Harness.baseDate.addingTimeInterval(clock.elapsed.seconds) }
        )
        self.manager = manager
        var contextSource: (() -> VoIPPushReadiness)?
        coordinator = VoIPPushCoordinator(reporter: kit, makeCallID: { PushHarness.generatedID }) {
            switch contextSource?() ?? .unavailable {
            case .ready: .ready(manager)
            case .notPaired: .notPaired
            case .unavailable: .unavailable
            }
        }
        contextSource = { [unowned self] in self.readiness }
    }

    var nowMs: Int64 { Harness.baseDate.addingTimeInterval(clock.elapsed.seconds).millisecondsSince1970 }

    func payload(_ callID: String = PushHarness.callID, age: Duration = .zero) -> VoIPCallPush.ParseResult {
        .call(VoIPCallPush(callID: callID, peer: Harness.caller, startTimestamp: nowMs - Int64(age.seconds * 1000)))
    }

    /// 送一条推送。返回时（同步）检查硬规则：mustReport 为真就必须已经向系统报告过这通。
    func push(
        _ payload: VoIPCallPush.ParseResult, mustReport: Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        coordinator.handle(payload, mustReport: mustReport) { [unowned self] in self.completions += 1 }
        if mustReport {
            let id: String = switch payload {
            case .call(let push): push.callID
            case .malformed(let callID): callID ?? PushHarness.generatedID
            }
            #expect(kit.didReport(id) || kit.hasCall(callID: id), "mustReport 为真时回调返回前没有报告", sourceLocation: sourceLocation)
        }
    }

    /// 等 PushKit 的完成回调。
    func waitForCompletion(_ count: Int = 1, sourceLocation: SourceLocation = #_sourceLocation) async {
        await until("完成回调被调用 \(count) 次", sourceLocation: sourceLocation) { self.completions >= count }
        await settle()
        #expect(completions == count, "完成回调只能调用一次", sourceLocation: sourceLocation)
    }

    func settle() async {
        for _ in 0..<300 { await Task.yield() }
    }

    func until(
        _ description: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool
    ) async {
        for _ in 0..<20_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("等待的条件没有成立：\(description)", sourceLocation: sourceLocation)
    }
}

// MARK: - 决策（纯函数）

@Suite("VoIP 推送决策")
struct VoIPPushTriageTests {
    let id = PushHarness.callID

    init() {
        // 断言按中文原文写：固定成简体中文，不受跑测试那台机器的语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    var push: VoIPCallPush { VoIPCallPush(callID: id, peer: "+8613800138000", startTimestamp: 1) }

    func decide(
        _ payload: VoIPCallPush.ParseResult, mustReport: Bool, _ readiness: VoIPPushReadiness,
        systemHas: Set<String> = []
    ) -> VoIPPushDecision {
        VoIPPushTriage.decide(payload, mustReport: mustReport, readiness: readiness, systemHasCall: { systemHas.contains($0) })
    }

    @Test("已配对：mustReport 为真先预报告，为假直接交给 CallManager")
    func ready() {
        #expect(decide(.call(push), mustReport: true, .ready) == .handOff(push, preReport: true))
        #expect(decide(.call(push), mustReport: false, .ready) == .handOff(push, preReport: false))
    }

    @Test("未配对：mustReport 为真报告后立即结束，为假忽略")
    func notPaired() {
        #expect(decide(.call(push), mustReport: true, .notPaired)
                == .reportAndEnd(callID: id, peer: nil, reason: .failed("未配对")))
        #expect(decide(.call(push), mustReport: false, .notPaired) == .ignore)
    }

    @Test("凭据读不出：按未接报告并带上号码；为假忽略")
    func unavailable() {
        #expect(decide(.call(push), mustReport: true, .unavailable)
                == .reportAndEnd(callID: id, peer: "+8613800138000", reason: .missed))
        #expect(decide(.call(push), mustReport: false, .unavailable) == .ignore)
    }

    @Test("负载坏：mustReport 为真报告后立即结束（能认出 call_id 就用它），为假忽略")
    func malformed() {
        for readiness in [VoIPPushReadiness.ready, .notPaired, .unavailable] {
            #expect(decide(.malformed(callID: nil), mustReport: true, readiness)
                    == .reportAndEnd(callID: nil, peer: nil, reason: .failed("来电推送无法识别")))
            #expect(decide(.malformed(callID: id), mustReport: true, readiness)
                    == .reportAndEnd(callID: id, peer: nil, reason: .failed("来电推送无法识别")))
            #expect(decide(.malformed(callID: id), mustReport: false, readiness) == .ignore)
        }
        #expect(decide(.malformed(callID: id), mustReport: true, .ready, systemHas: [id]) == .alreadyReported)
    }

    @Test("系统里已有同一 call_id：不论 mustReport 和状态都不再报告")
    func alreadyInSystem() {
        for readiness in [VoIPPushReadiness.ready, .notPaired, .unavailable] {
            for mustReport in [true, false] {
                #expect(decide(.call(push), mustReport: mustReport, readiness, systemHas: [id]) == .alreadyReported)
            }
        }
    }

    @Test("后续：被认领的不动，没被认领的结束")
    func followUp() {
        typealias T = VoIPPushTriage
        for outcome in [IncomingCallOutcome.reported, .rejectedBySystem, .expired] {
            #expect(T.followUp(outcome, preReported: true, managerIsHandling: false) == .none)
        }
        #expect(T.followUp(.duplicate, preReported: true, managerIsHandling: false) == .endPreReport(.missed))
        #expect(T.followUp(.duplicate, preReported: true, managerIsHandling: true) == .none)
        #expect(T.followUp(.rejectedBusy, preReported: true, managerIsHandling: true) == .endPreReport(.missed))
        for outcome in [IncomingCallOutcome.reported, .duplicate, .rejectedBusy, .rejectedBySystem, .expired] {
            #expect(T.followUp(outcome, preReported: false, managerIsHandling: false) == .none)
        }
    }
}

// MARK: - 端到端：推送 → CallKit → CallManager

@MainActor
@Suite("VoIP 推送处理")
struct VoIPPushCoordinatorTests {
    let id = PushHarness.callID

    init() {
        // 断言按中文原文写：固定成简体中文，不受跑测试那台机器的语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    @Test("已配对、mustReport 为真：回调里同步预报告，CallManager 认领后开始振铃")
    func pairedMustReport() async {
        let h = PushHarness()
        h.push(h.payload(), mustReport: true)
        #expect(h.kit.events == [.preReported(id, Harness.caller)])
        await h.waitForCompletion()
        #expect(h.kit.events == [.preReported(id, Harness.caller), .claimed(id)])
        #expect(h.manager.current?.phase == .incomingRinging)
        await h.until("调了 ready") { h.client.callReadyIDs == [self.id] }
        #expect(h.kit.unclaimed.isEmpty)
    }

    @Test("已配对、mustReport 为假：由 CallManager 照常报告")
    func pairedNoMustReport() async {
        let h = PushHarness()
        h.push(h.payload(), mustReport: false)
        await h.waitForCompletion()
        #expect(h.kit.events == [.reported(id, Harness.caller)])
        #expect(h.manager.current?.phase == .incomingRinging)
    }

    @Test("交给 CallManager 前通知 app（后台时要先连事件流）")
    func handOffHook() async {
        let h = PushHarness()
        var handedOff: [String] = []
        h.coordinator.onHandOff = { handedOff.append($0.callID) }
        h.push(h.payload(), mustReport: true)
        #expect(handedOff == [id])
        await h.waitForCompletion()
    }

    @Test("未配对：mustReport 为真报告后立即结束，为假什么都不报")
    func notPaired() async {
        let h = PushHarness(readiness: .notPaired)
        h.push(h.payload(), mustReport: true)
        await h.waitForCompletion()
        #expect(h.kit.events == [.reportedAndEnded(id, nil, .failed("未配对"))])

        h.push(h.payload(PushHarness.otherID), mustReport: false)
        await h.waitForCompletion(2)
        #expect(h.kit.events.count == 1)
        #expect(h.manager.current == nil)
        #expect(h.client.callReadyIDs.isEmpty)
    }

    @Test("凭据读不出（重启后未解锁）：mustReport 为真按未接报告，为假忽略")
    func credentialsUnavailable() async {
        let h = PushHarness(readiness: .unavailable)
        h.push(h.payload(), mustReport: true)
        await h.waitForCompletion()
        #expect(h.kit.events == [.reportedAndEnded(id, Harness.caller, .missed)])
        h.push(h.payload(PushHarness.otherID), mustReport: false)
        await h.waitForCompletion(2)
        #expect(h.kit.events.count == 1)
    }

    @Test("负载坏：mustReport 为真用认得出的或新生成的 ID 报告后结束，为假忽略")
    func malformed() async {
        let h = PushHarness()
        h.push(.malformed(callID: nil), mustReport: true)
        await h.waitForCompletion()
        #expect(h.kit.events == [.reportedAndEnded(PushHarness.generatedID, nil, .failed("来电推送无法识别"))])

        h.push(.malformed(callID: id), mustReport: true)
        await h.waitForCompletion(2)
        #expect(h.kit.events.last == .reportedAndEnded(id, nil, .failed("来电推送无法识别")))

        h.push(.malformed(callID: PushHarness.otherID), mustReport: false)
        await h.waitForCompletion(3)
        #expect(h.kit.events.count == 2)
        #expect(h.manager.current == nil)
    }

    @Test("重复 call_id、系统里还在振铃：不再报告，原来那通不受影响")
    func duplicateWhileRinging() async {
        let h = PushHarness()
        h.push(h.payload(), mustReport: true)
        await h.waitForCompletion()
        for mustReport in [true, false] {
            h.push(h.payload(), mustReport: mustReport)
        }
        await h.waitForCompletion(3)
        #expect(h.kit.events == [.preReported(id, Harness.caller), .claimed(id)])
        #expect(h.manager.current?.phase == .incomingRinging)
    }

    @Test("重复 call_id、那通已经结束：mustReport 为真补报后立即结束，为假忽略")
    func duplicateAfterEnded() async {
        let h = PushHarness()
        h.push(h.payload(), mustReport: false)
        await h.waitForCompletion()
        h.manager.decline()
        #expect(h.kit.events.last == .ended(id, .declined))

        h.push(h.payload(), mustReport: true)
        await h.waitForCompletion(2)
        #expect(Array(h.kit.events.suffix(2)) == [.preReported(id, Harness.caller), .ended(id, .missed)])
        #expect(h.kit.live.isEmpty)

        let count = h.kit.events.count
        h.push(h.payload(), mustReport: false)
        await h.waitForCompletion(3)
        #expect(h.kit.events.count == count)
    }

    @Test("已有通话时来另一通：mustReport 为真补报后立即结束，网关拒掉这通；当前通话不受影响")
    func busyMustReport() async throws {
        let h = PushHarness()
        let outgoing = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("去电已发出") { h.transport.startedCallIDs == [outgoing.id] }

        h.push(h.payload(), mustReport: true)
        await h.waitForCompletion()
        #expect(Array(h.kit.events.suffix(2)) == [.preReported(id, Harness.caller), .ended(id, .missed)])
        await h.until("网关拒掉") { h.client.rejectedIDs == [self.id] }
        #expect(h.manager.current?.id == outgoing.id)
        #expect(h.manager.current?.isLive == true)
    }

    @Test("事件流来的新来电正在核对本地通话时推送到达：核对完转成忙线，预报告也被收掉")
    func busyAfterVerifyEndsPreReport() async throws {
        let h = PushHarness()
        let outgoing = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("去电已发出") { h.transport.startedCallIDs == [outgoing.id] }
        h.transport.emit(.connected(callID: outgoing.id))
        await h.until("通话中") { h.manager.current?.phase == .active }
        h.client.setRecord(CallRecord(
            id: outgoing.id, peer: Harness.caller, direction: .outgoing, startTimestamp: h.nowMs, answerTimestamp: h.nowMs))
        h.clock.advance(by: .seconds(30))
        let gate = Gate()
        h.client.setLookupGate(gate)

        h.source.send(.call(CallRecord(id: id, peer: Harness.caller, direction: .incoming, startTimestamp: h.nowMs)))
        await h.until("开始核对") { gate.waiterCount == 1 }
        h.push(h.payload(), mustReport: true)
        await h.waitForCompletion()
        #expect(h.kit.unclaimed == [id], "核对还没结束，预报告要留给 CallManager")

        gate.open()
        await h.until("网关拒掉") { h.client.rejectedIDs == [self.id] }
        #expect(h.kit.unclaimed.isEmpty)
        #expect(!h.kit.live.contains(id))
        #expect(h.kit.events.last == .ended(id, .missed))
        #expect(h.manager.current?.id == outgoing.id)
    }

    @Test("已有通话时来另一通：mustReport 为假不报告，网关拒掉这通")
    func busyNoMustReport() async throws {
        let h = PushHarness()
        let outgoing = try h.manager.startOutgoing(to: Harness.caller)
        await h.until("去电已发出") { h.transport.startedCallIDs == [outgoing.id] }

        h.push(h.payload(), mustReport: false)
        await h.waitForCompletion()
        #expect(!h.kit.didReport(id))
        await h.until("网关拒掉") { h.client.rejectedIDs == [self.id] }
        #expect(h.manager.current?.id == outgoing.id)
    }

    @Test("已过期：mustReport 为真补报后立即结束且不调 ready，为假什么都不报")
    func expired() async {
        let h = PushHarness()
        h.push(h.payload(age: .seconds(120)), mustReport: true)
        await h.waitForCompletion()
        #expect(h.kit.events == [.preReported(id, Harness.caller), .claimed(id), .ended(id, .missed)])
        #expect(h.kit.live.isEmpty)

        h.push(h.payload(PushHarness.otherID, age: .seconds(120)), mustReport: false)
        await h.waitForCompletion(2)
        #expect(h.kit.events.count == 3)
        await h.settle()
        #expect(h.client.callReadyIDs.isEmpty)
        #expect(h.manager.current == nil)
    }
}
