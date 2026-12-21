import CallKit
import Foundation
import SimlinkCalls
import SimlinkCore
import Testing
@testable import Simlink

// MARK: - 假 CallKit

private final class FakeProvider: CallKitProviding {
    enum Report: Equatable {
        case incoming(UUID, CallKitCallUpdate)
        case updated(UUID, CallKitCallUpdate)
        case ended(UUID, CXCallEndedReason)
        case connecting(UUID)
        case connected(UUID)
    }

    private(set) var reports: [Report] = []
    /// 还没答复的 reportNewIncomingCall。
    private var pending: [UUID: @MainActor (CallKitFailure?) -> Void] = [:]

    var incomingCount: Int {
        reports.filter { if case .incoming = $0 { true } else { false } }.count
    }

    /// 系统答复一次 reportNewIncomingCall。
    func reply(_ uuid: UUID, _ failure: CallKitFailure? = nil) {
        pending.removeValue(forKey: uuid)?(failure)
    }

    func reportNewIncomingCall(
        with uuid: UUID, update: CallKitCallUpdate, completion: @escaping @MainActor (CallKitFailure?) -> Void
    ) {
        reports.append(.incoming(uuid, update))
        pending[uuid] = completion
    }

    func reportCall(with uuid: UUID, updated update: CallKitCallUpdate) { reports.append(.updated(uuid, update)) }
    func reportCall(with uuid: UUID, endedAt date: Date?, reason: CXCallEndedReason) { reports.append(.ended(uuid, reason)) }
    func reportOutgoingCall(with uuid: UUID, startedConnectingAt date: Date?) { reports.append(.connecting(uuid)) }
    func reportOutgoingCall(with uuid: UUID, connectedAt date: Date?) { reports.append(.connected(uuid)) }
}

private final class FakeController: CallKitControlling {
    private(set) var requests: [CallKitRequest] = []
    var failure: CallKitFailure?

    func request(_ request: CallKitRequest, completion: @escaping @MainActor (CallKitFailure?) -> Void) {
        requests.append(request)
        completion(failure)
    }
}

/// 一个 CXAction 的应答记录：必须恰好应答一次。
private final class ActionProbe {
    private(set) var answers: [String] = []
    let id = UUID()

    var responder: CallKitActionResponder {
        CallKitActionResponder(fulfill: { self.answers.append("fulfill") }, fail: { self.answers.append("fail") })
    }

    var outcome: String? {
        answers.count == 1 ? answers[0] : (answers.isEmpty ? nil : "应答了 \(answers.count) 次")
    }
}

private final class ActionLog {
    var actions: [SystemCallAction] = []
}

/// 每次配置音频会话时，系统那边已经收到了几次报告、几个请求：用来断言"先配置、再报告"。
private final class AudioPreparationLog {
    var reportsSoFar: [Int] = []
    var requestsSoFar: [Int] = []
}

private struct Fixture {
    let kit: CallKitCallUI
    let provider: FakeProvider
    let controller: FakeController
    let log: ActionLog
    let audio: AudioPreparationLog

    static let id = "c26eaee3-2404-4c2c-be39-a44bc0f511a8"
    static let uuid = UUID(uuidString: id)!
    static let peer: PeerID = "+8613800138000"

    init() {
        let provider = FakeProvider()
        let controller = FakeController()
        let audio = AudioPreparationLog()
        self.provider = provider
        self.controller = controller
        self.audio = audio
        kit = CallKitCallUI(provider: provider, controller: controller, prepareAudioSession: {
            audio.reportsSoFar.append(provider.reports.count)
            audio.requestsSoFar.append(controller.requests.count)
        })
        let log = ActionLog()
        self.log = log
        let stream = kit.actions
        Task { for await action in stream { log.actions.append(action) } }
    }

    /// 报告一通来电并让系统接受。
    func incomingCall() async throws {
        let kit = kit
        let task = Task { try await kit.reportIncoming(callID: Self.id, peer: Self.peer) }
        await until { self.provider.incomingCount == 1 }
        provider.reply(Self.uuid)
        try await task.value
    }

    func settle() async {
        for _ in 0..<200 { await Task.yield() }
    }

    func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("等待的条件没有成立", sourceLocation: sourceLocation)
    }
}

// MARK: - 测试

@MainActor
@Suite("CallKit 适配器")
struct CallKitAdapterTests {
    let id = Fixture.id
    let uuid = Fixture.uuid
    let peer = Fixture.peer

    init() {
        // 断言按中文原文写：固定成简体中文，不受跑测试的模拟器语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    // MARK: 来电

    @Test("来电：号码作为 handle 交给系统（系统按通讯录显示人名），系统接受后返回")
    func incoming() async throws {
        let f = Fixture()
        try await f.incomingCall()
        #expect(f.provider.reports == [.incoming(uuid, CallKitCallUpdate(peer: peer))])
        #expect(CallKitCallUpdate(peer: peer).handle == peer)
        #expect(CallKitCallUpdate(peer: peer).callerName == nil)
        #expect(f.kit.hasCall(callID: id))
    }

    @Test("隐藏号码、号码未知：不给 handle，给一个显示名")
    func incomingWithoutNumber() {
        #expect(CallKitCallUpdate(peer: "") == CallKitCallUpdate(peer: ""))
        #expect(CallKitCallUpdate(peer: "").handle == nil)
        #expect(CallKitCallUpdate(peer: "").callerName == "未知号码")
        #expect(CallKitCallUpdate(peer: nil).handle == nil)
        #expect(CallKitCallUpdate(peer: nil).callerName != nil)
    }

    @Test("系统因勿扰、专注等静默过滤来电：抛 filteredSilently（CallManager 按未接处理），系统里没有这通",
          arguments: [3, 5, 7])
    func incomingFilteredSilently(code: Int) async {
        let f = Fixture()
        let kit = f.kit
        let task = Task { try await kit.reportIncoming(callID: Fixture.id, peer: Fixture.peer) }
        await f.until { f.provider.incomingCount == 1 }
        f.provider.reply(uuid, CallKitFailure(domain: CXErrorDomainIncomingCall, code: code))
        await #expect(throws: SystemCallUIError.filteredSilently) { try await task.value }
        #expect(!f.kit.hasCall(callID: id))
    }

    @Test("系统因屏蔽名单等拒绝来电：原样抛 CallKit 错误（CallManager 让服务端拒接）", arguments: [0, 4])
    func incomingRefused(code: Int) async {
        let f = Fixture()
        let kit = f.kit
        let task = Task { try await kit.reportIncoming(callID: Fixture.id, peer: Fixture.peer) }
        await f.until { f.provider.incomingCount == 1 }
        f.provider.reply(uuid, CallKitFailure(domain: CXErrorDomainIncomingCall, code: code))
        await #expect(throws: CallKitFailure(domain: CXErrorDomainIncomingCall, code: code)) { try await task.value }
        #expect(!f.kit.hasCall(callID: id))
    }

    @Test("预报告被勿扰过滤后再认领：同样抛 filteredSilently")
    func preReportFilteredThenClaim() async {
        let f = Fixture()
        f.kit.preReportIncoming(callID: id, peer: peer)
        f.provider.reply(uuid, CallKitFailure(domain: CXErrorDomainIncomingCall, code: 3))
        await #expect(throws: SystemCallUIError.filteredSilently) {
            try await f.kit.reportIncoming(callID: Fixture.id, peer: Fixture.peer)
        }
        #expect(f.kit.trackedCallCount == 0)
    }

    @Test("忙线拒掉的来电：没被认领的预报告按未接结束；已认领的不动")
    func releaseIncoming() async throws {
        let f = Fixture()
        f.kit.preReportIncoming(callID: id, peer: peer)
        f.provider.reply(uuid)
        f.kit.releaseIncoming(callID: id)
        #expect(f.provider.reports.last == .ended(uuid, .unanswered))
        #expect(!f.kit.hasCall(callID: id))

        let g = Fixture()
        try await g.incomingCall()
        g.kit.releaseIncoming(callID: id)
        #expect(g.kit.hasCall(callID: id))
        #expect(g.provider.reports.count == 1)
    }

    @Test("预报告是同步发出的；之后同一 callID 的 reportIncoming 是认领，不报第二次")
    func preReportThenClaim() async throws {
        let f = Fixture()
        f.kit.preReportIncoming(callID: id, peer: peer)
        #expect(f.provider.reports == [.incoming(uuid, CallKitCallUpdate(peer: peer))])
        #expect(f.kit.hasCall(callID: id))

        let kit = f.kit
        let claim = Task { try await kit.reportIncoming(callID: Fixture.id, peer: Fixture.peer) }
        await f.settle()
        f.provider.reply(uuid)
        try await claim.value
        #expect(f.provider.incomingCount == 1)

        // 认领之后不能被当成多余的预报告结束掉。
        f.kit.endUnclaimedPreReport(callID: id, reason: .missed)
        #expect(f.kit.hasCall(callID: id))
    }

    @Test("系统先答复、CallManager 后认领：认领立即返回系统的结果")
    func claimAfterReply() async throws {
        let f = Fixture()
        f.kit.preReportIncoming(callID: id, peer: nil)
        f.provider.reply(uuid)
        try await f.kit.reportIncoming(callID: id, peer: peer)
        // 预报告时号码还不知道，认领时补上。
        #expect(f.provider.reports.last == .updated(uuid, CallKitCallUpdate(peer: peer)))

        let g = Fixture()
        g.kit.preReportIncoming(callID: id, peer: peer)
        g.provider.reply(uuid, CallKitFailure(domain: CXErrorDomainIncomingCall, code: 4))
        #expect(!g.kit.hasCall(callID: id))
        await #expect(throws: CallKitFailure.self) { try await g.kit.reportIncoming(callID: Fixture.id, peer: Fixture.peer) }
        #expect(g.kit.trackedCallCount == 0)
    }

    @Test("没被认领的预报告：按未接结束")
    func endUnclaimed() {
        let f = Fixture()
        f.kit.preReportIncoming(callID: id, peer: peer)
        f.provider.reply(uuid)
        f.kit.endUnclaimedPreReport(callID: id, reason: .missed)
        #expect(f.provider.reports.last == .ended(uuid, .unanswered))
        #expect(!f.kit.hasCall(callID: id))
    }

    @Test("上次被系统拒掉的同一通再来推送：重新报告，不能当作已报告")
    func preReportAgainAfterRefusal() {
        let f = Fixture()
        f.kit.preReportIncoming(callID: id, peer: peer)
        f.provider.reply(uuid, CallKitFailure(domain: CXErrorDomainIncomingCall, code: 3))
        f.kit.preReportIncoming(callID: id, peer: peer)
        #expect(f.provider.incomingCount == 2)
    }

    @Test("报告后立即结束：系统接受后按原因结束，再调完成回调；被拒时只调完成回调")
    func reportAndEnd() {
        let f = Fixture()
        var completions = 0
        f.kit.reportAndEnd(callID: id, peer: nil, reason: .failed("未配对")) { completions += 1 }
        #expect(f.provider.reports == [.incoming(uuid, CallKitCallUpdate(peer: nil))])
        #expect(completions == 0)
        f.provider.reply(uuid)
        #expect(f.provider.reports.last == .ended(uuid, .failed))
        #expect(completions == 1)
        #expect(!f.kit.hasCall(callID: id))

        let other = UUID()
        f.kit.reportAndEnd(callID: other.uuidString.lowercased(), peer: peer, reason: .missed) { completions += 1 }
        f.provider.reply(other, CallKitFailure(domain: CXErrorDomainIncomingCall, code: 3))
        #expect(completions == 2)
        #expect(f.provider.reports.last == .incoming(other, CallKitCallUpdate(peer: peer)))
    }

    // MARK: 接听

    @Test("系统界面接听：转给 CallManager，真正接通后才 fulfill")
    func answerFulfilledOnConnect() async throws {
        let f = Fixture()
        try await f.incomingCall()
        let probe = ActionProbe()
        f.kit.perform(.answer(uuid), actionID: probe.id, responder: probe.responder)
        await f.until { f.log.actions == [.answer(callID: self.id)] }
        #expect(probe.outcome == nil, "还没接通，不能应答")
        f.kit.reportConnected(callID: id)
        #expect(probe.outcome == "fulfill")
    }

    @Test("接听请求发给服务端后就 fulfill（不等接通）：系统随即激活音频；之后的接通不再重复应答")
    func answerFulfilledWhenSent() async throws {
        let f = Fixture()
        try await f.incomingCall()
        let probe = ActionProbe()
        f.kit.perform(.answer(uuid), actionID: probe.id, responder: probe.responder)
        await f.until { f.log.actions == [.answer(callID: self.id)] }
        #expect(probe.outcome == nil, "接听请求还没发出，不能应答")
        f.kit.reportAnswerSent(callID: id)
        #expect(probe.outcome == "fulfill")
        f.kit.reportConnected(callID: id)
        f.kit.reportAnswerSent(callID: id)
        #expect(probe.answers == ["fulfill"], "只应答一次")
        // 接听请求发出后、通话结束前系统再来一次接听动作（app 内接听转成的 CXAnswerCallAction）：当场应答。
        let again = ActionProbe()
        f.kit.perform(.answer(uuid), actionID: again.id, responder: again.responder)
        #expect(again.outcome == "fulfill")
    }

    @Test("app 内接听：接听请求先发出、系统后执行接听动作时当场 fulfill")
    func inAppAnswerSentBeforeSystemAction() async throws {
        let f = Fixture()
        try await f.incomingCall()
        f.kit.reportAnswering(callID: id)
        f.kit.reportAnswerSent(callID: id)
        let probe = ActionProbe()
        f.kit.perform(.answer(uuid), actionID: probe.id, responder: probe.responder)
        #expect(probe.outcome == "fulfill")
        #expect(f.controller.requests == [.answer(uuid)])
    }

    @Test("每次向系统报告来电、请求去电之前，先同步配置音频会话的类别")
    func configuresAudioBeforeReporting() async throws {
        let f = Fixture()
        try await f.incomingCall()
        #expect(f.audio.reportsSoFar == [0], "报告来电之前")
        f.kit.reportEnded(callID: id, reason: .remoteHangUp)

        let other = UUID()
        f.kit.preReportIncoming(callID: other.uuidString.lowercased(), peer: peer)
        #expect(f.audio.reportsSoFar.last == f.provider.reports.count - 1, "预报告之前")

        let third = UUID()
        f.kit.reportAndEnd(callID: third.uuidString.lowercased(), peer: peer, reason: .missed) {}
        #expect(f.audio.reportsSoFar.last == f.provider.reports.count - 1, "补报来电之前")

        let outgoing = UUID()
        let before = f.controller.requests.count
        try await f.kit.reportOutgoingStarted(callID: outgoing.uuidString.lowercased(), peer: peer)
        #expect(f.audio.requestsSoFar.last == before, "请求去电之前")
        #expect(f.audio.reportsSoFar.count == 4)
    }

    @Test("接听后没接通就结束：接听动作 fail，系统按未接结束")
    func answerFailsWhenCallEnds() async throws {
        let f = Fixture()
        try await f.incomingCall()
        let probe = ActionProbe()
        f.kit.perform(.answer(uuid), actionID: probe.id, responder: probe.responder)
        f.kit.reportEnded(callID: id, reason: .missed)
        #expect(probe.outcome == "fail")
        #expect(f.provider.reports.last == .ended(uuid, .unanswered))
        #expect(!f.kit.hasCall(callID: id))
    }

    @Test("接听动作超时：不再应答它，向系统补报失败，转给 CallManager 的是接听超时而不是挂断")
    func answerTimeout() async throws {
        let f = Fixture()
        try await f.incomingCall()
        let probe = ActionProbe()
        f.kit.perform(.answer(uuid), actionID: probe.id, responder: probe.responder)
        f.kit.actionTimedOut(actionID: probe.id)
        #expect(f.provider.reports.last == .ended(uuid, .failed))
        #expect(!f.kit.hasCall(callID: id))
        await f.until { f.log.actions == [.answer(callID: self.id), .answerTimedOut(callID: self.id)] }
        let reportsBefore = f.provider.reports
        f.kit.reportConnected(callID: id)
        f.kit.reportEnded(callID: id, reason: .failed("接听超时"))
        #expect(probe.answers.isEmpty)
        #expect(f.controller.requests.isEmpty)
        #expect(f.provider.reports == reportsBefore)
    }

    @Test("别的动作超时不影响通话")
    func otherActionTimeout() async throws {
        let f = Fixture()
        try await f.incomingCall()
        f.kit.actionTimedOut(actionID: UUID())
        #expect(f.kit.hasCall(callID: id))
        #expect(f.provider.reports.count == 1)
    }

    @Test("app 内接听、静音：经 CXCallController 请求；系统执行回来时照常转给 CallManager（它会去重）")
    func inAppRequests() async throws {
        let f = Fixture()
        try await f.incomingCall()
        f.kit.reportAnswering(callID: id)
        f.kit.reportMuted(callID: id, isMuted: true)
        #expect(f.controller.requests == [.answer(uuid), .setMuted(uuid, true)])
    }

    // MARK: 挂断

    @Test("系统界面挂断：转给 CallManager 并 fulfill；随后 CallManager 的结束报告不再重复")
    func endFromSystem() async throws {
        let f = Fixture()
        try await f.incomingCall()
        let probe = ActionProbe()
        f.kit.perform(.end(uuid), actionID: probe.id, responder: probe.responder)
        #expect(probe.outcome == "fulfill")
        await f.until { f.log.actions == [.end(callID: self.id)] }
        let reportsBefore = f.provider.reports
        f.kit.reportEnded(callID: id, reason: .declined)
        #expect(f.provider.reports == reportsBefore)
        #expect(f.controller.requests.isEmpty)
    }

    @Test("app 内挂断：请求 CXEndCallAction；系统执行时 fulfill，不再转回 CallManager")
    func endFromApp() async throws {
        let f = Fixture()
        try await f.incomingCall()
        f.kit.reportEnded(callID: id, reason: .localHangUp)
        #expect(f.controller.requests == [.end(uuid)])
        let probe = ActionProbe()
        f.kit.perform(.end(uuid), actionID: probe.id, responder: probe.responder)
        #expect(probe.outcome == "fulfill")
        await f.settle()
        #expect(f.log.actions.isEmpty)
        #expect(f.kit.trackedCallCount == 0)
    }

    @Test("app 内挂断但请求被拒：直接向系统报告结束")
    func endRequestRefused() async throws {
        let f = Fixture()
        try await f.incomingCall()
        f.controller.failure = CallKitFailure(domain: CXErrorDomainRequestTransaction, code: 4)
        f.kit.reportEnded(callID: id, reason: .declined)
        #expect(f.provider.reports.last == .ended(uuid, .remoteEnded))
        #expect(f.kit.trackedCallCount == 0)
    }

    @Test("对端挂断、超时、失败、别处接走：reportCall(endedAt:reason:)")
    func remoteEnded() async throws {
        let f = Fixture()
        try await f.incomingCall()
        f.kit.reportEnded(callID: id, reason: .answeredElsewhere)
        #expect(f.provider.reports.last == .ended(uuid, .answeredElsewhere))
        #expect(f.controller.requests.isEmpty)
    }

    @Test("结束原因的映射")
    func endedReasonMapping() {
        #expect(CallKitCallUI.endedReason(for: .remoteHangUp) == .remoteEnded)
        #expect(CallKitCallUI.endedReason(for: .remoteBusy) == .remoteEnded)
        #expect(CallKitCallUI.endedReason(for: .missed) == .unanswered)
        #expect(CallKitCallUI.endedReason(for: .noAnswer) == .unanswered)
        #expect(CallKitCallUI.endedReason(for: .answeredElsewhere) == .answeredElsewhere)
        #expect(CallKitCallUI.endedReason(for: .failed("x")) == .failed)
    }

    // MARK: 去电

    @Test("去电：经 CXStartCallAction 告知系统，系统执行时 fulfill，并按阶段报告正在连接、已接通")
    func outgoing() async throws {
        let f = Fixture()
        try await f.kit.reportOutgoingStarted(callID: id, peer: peer)
        #expect(f.controller.requests == [.start(uuid, handle: peer)])
        let probe = ActionProbe()
        f.kit.perform(.start(uuid), actionID: probe.id, responder: probe.responder)
        #expect(probe.outcome == "fulfill")
        f.kit.reportOutgoingConnecting(callID: id)
        f.kit.reportConnected(callID: id)
        #expect(f.provider.reports == [
            .updated(uuid, CallKitCallUpdate(peer: peer)), .connecting(uuid), .connected(uuid),
        ])
    }

    @Test("去电被系统拒绝：抛错，系统里没有这通")
    func outgoingRefused() async {
        let f = Fixture()
        f.controller.failure = CallKitFailure(domain: CXErrorDomainRequestTransaction, code: 7)
        await #expect(throws: CallKitFailure.self) { try await f.kit.reportOutgoingStarted(callID: Fixture.id, peer: Fixture.peer) }
        #expect(f.kit.trackedCallCount == 0)
    }

    // MARK: 其他动作

    @Test("静音、按键：转给 CallManager 并 fulfill；按键只留合法字符")
    func muteAndDTMF() async throws {
        let f = Fixture()
        try await f.incomingCall()
        let mute = ActionProbe()
        let dtmf = ActionProbe()
        let junk = ActionProbe()
        f.kit.perform(.setMuted(uuid, true), actionID: mute.id, responder: mute.responder)
        f.kit.perform(.playDTMF(uuid, "1a#"), actionID: dtmf.id, responder: dtmf.responder)
        f.kit.perform(.playDTMF(uuid, "ab"), actionID: junk.id, responder: junk.responder)
        #expect(mute.outcome == "fulfill")
        #expect(dtmf.outcome == "fulfill")
        #expect(junk.outcome == "fail")
        await f.until {
            f.log.actions == [.setMuted(callID: self.id, isMuted: true), .playDTMF(callID: self.id, digits: "1#")]
        }
    }

    @Test("不认识的通话、不支持的动作：每个动作都应答，不会悬着")
    func unknownCalls() {
        let f = Fixture()
        let other = UUID()
        let probes = (0..<6).map { _ in ActionProbe() }
        f.kit.perform(.answer(other), actionID: probes[0].id, responder: probes[0].responder)
        f.kit.perform(.setMuted(other, true), actionID: probes[1].id, responder: probes[1].responder)
        f.kit.perform(.playDTMF(other, "1"), actionID: probes[2].id, responder: probes[2].responder)
        f.kit.perform(.unsupported, actionID: probes[3].id, responder: probes[3].responder)
        // 不经 app 入口、系统自己发起的去电：去电只走 app 的统一入口。
        f.kit.perform(.start(other), actionID: probes[4].id, responder: probes[4].responder)
        f.kit.perform(.end(other), actionID: probes[5].id, responder: probes[5].responder)
        #expect(probes.map(\.outcome) == ["fail", "fail", "fail", "fail", "fail", "fulfill"])
    }

    @Test("CallKit 重置：所有通话转成结束交给 CallManager，并清空")
    func reset() async throws {
        let f = Fixture()
        try await f.incomingCall()
        let probe = ActionProbe()
        f.kit.perform(.answer(uuid), actionID: probe.id, responder: probe.responder)
        f.kit.providerDidReset()
        await f.until { f.log.actions == [.answer(callID: self.id), .end(callID: self.id)] }
        #expect(f.kit.trackedCallCount == 0)
        // 重置后不需要再应答任何动作。
        #expect(probe.answers.isEmpty)
    }

    @Test("音频会话激活、失效转给 CallManager")
    func audioSession() async {
        let f = Fixture()
        f.kit.audioSessionDidActivate()
        f.kit.audioSessionDidDeactivate()
        await f.until { f.log.actions == [.audioSessionActivated, .audioSessionDeactivated] }
    }

    @Test("每次读取 actions 换一条新流（新的配对、新的 CallManager），旧流结束")
    func actionsStreamHandOver() async {
        let kit = CallKitCallUI(provider: FakeProvider(), controller: FakeController())
        let old = kit.actions
        let new = kit.actions
        var oldIterator = old.makeAsyncIterator()
        #expect(await oldIterator.next() == nil)
        kit.audioSessionDidActivate()
        var newIterator = new.makeAsyncIterator()
        #expect(await newIterator.next() == .audioSessionActivated)
    }
}
