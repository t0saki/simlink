import Foundation
import Synchronization
import Testing
@testable import SimlinkCalls

// MARK: - 闸门

/// 让一次异步调用停在中间，由测试决定何时放行。
final class Gate: Sendable {
    private let state = Mutex<(isOpen: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { s in
                if s.isOpen { return true }
                s.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    var waiterCount: Int { state.withLock { $0.waiters.count } }

    func open() {
        let waiters = state.withLock { s in
            s.isOpen = true
            defer { s.waiters.removeAll() }
            return s.waiters
        }
        waiters.forEach { $0.resume() }
    }
}

// MARK: - 网关

final class FakeGatewayClient: GatewayClient {
    private struct State {
        var callReadyIDs: [String] = []
        var rejectedIDs: [String] = []
        var hungUpIDs: [String] = []
        var hangUpError: GatewayError?
        var lookedUpIDs: [String] = []
        /// 按顺序消费；用完后返回 `.ringing`。
        var callReadyResults: [Result<CallReadyResponse, GatewayError>] = []
        var callReadyGate: Gate?
        var records: [String: CallRecord] = [:]
        /// 设置后 `call(id:)` 一律抛它（模拟网络错误）；否则查不到时抛 404。
        var lookupError: GatewayError?
        var lookupGate: Gate?
    }

    private let state = Mutex(State())

    var callReadyIDs: [String] { state.withLock { $0.callReadyIDs } }
    var rejectedIDs: [String] { state.withLock { $0.rejectedIDs } }
    var hungUpIDs: [String] { state.withLock { $0.hungUpIDs } }
    var lookedUpIDs: [String] { state.withLock { $0.lookedUpIDs } }

    func setCallReadyResults(_ results: [Result<CallReadyResponse, GatewayError>]) {
        state.withLock { $0.callReadyResults = results }
    }

    func setCallReadyGate(_ gate: Gate?) {
        state.withLock { $0.callReadyGate = gate }
    }

    func setRecord(_ record: CallRecord) {
        state.withLock { $0.records[record.id] = record }
    }

    func setLookupError(_ error: GatewayError?) {
        state.withLock { $0.lookupError = error }
    }

    func setLookupGate(_ gate: Gate?) {
        state.withLock { $0.lookupGate = gate }
    }

    func setHangUpError(_ error: GatewayError?) {
        state.withLock { $0.hangUpError = error }
    }

    func callReady(id: String) async throws -> CallReadyResponse {
        let gate = state.withLock { s in
            s.callReadyIDs.append(id)
            return s.callReadyGate
        }
        await gate?.wait()
        let result: Result<CallReadyResponse, GatewayError> = state.withLock { s in
            s.callReadyResults.isEmpty ? .success(.ringing) : s.callReadyResults.removeFirst()
        }
        return try result.get()
    }

    func rejectCall(id: String) async throws {
        state.withLock { $0.rejectedIDs.append(id) }
    }

    func hangUpCall(id: String) async throws {
        let error = state.withLock { s in
            s.hungUpIDs.append(id)
            return s.hangUpError
        }
        if let error { throw error }
    }

    func call(id: String) async throws -> CallRecord {
        let gate = state.withLock { s in
            s.lookedUpIDs.append(id)
            return s.lookupGate
        }
        await gate?.wait()
        let (record, error) = state.withLock { s in (s.records[id], s.lookupError) }
        if let error { throw error }
        guard let record else { throw GatewayError.server(status: 404, code: "not_found", message: "") }
        return record
    }

    func config() async throws -> GatewayConfig { throw GatewayError.transport("unused") }
    func status() async throws -> GatewayStatus { throw GatewayError.transport("unused") }
    func sync(since: String, limit: Int) async throws -> SyncPage { throw GatewayError.transport("unused") }
    func sendMessage(to peer: PeerID, body: String, clientID: String) async throws -> Message {
        throw GatewayError.transport("unused")
    }
    func deleteMessage(id: String) async throws {}
    func markThreadRead(peer: PeerID, upToTimestamp: Int64) async throws {}
    func deleteThread(peer: PeerID, upToTimestamp: Int64) async throws {}
    func markCallsSeen(upToTimestamp: Int64) async throws {}
    func updateDevice(_ info: DeviceInfo) async throws {}
    func unpair() async throws {}
}

final class FakeEventSource: GatewayEventSource {
    private let continuations = Mutex<[AsyncStream<GatewayEvent>.Continuation]>([])

    var subscriberCount: Int { continuations.withLock { $0.count } }

    func subscribe() -> AsyncStream<GatewayEvent> {
        let (stream, continuation) = AsyncStream<GatewayEvent>.makeStream()
        continuations.withLock { $0.append(continuation) }
        return stream
    }

    func send(_ event: GatewayEvent) {
        continuations.withLock { $0 }.forEach { $0.yield(event) }
    }
}

// MARK: - SIP

@MainActor
final class FakeTransport: CallTransport {
    enum Call: Hashable {
        case register
        case unregister
        case startCall(number: String, callID: String)
        case answer(String)
        case end(String, TransportHangupReason)
        case setMuted(Bool, String)
        case dtmf(String, String)
        case audioSession(Bool)
    }

    let events: AsyncStream<CallTransportEvent>
    private let continuation: AsyncStream<CallTransportEvent>.Continuation
    private(set) var calls: [Call] = []
    /// 依次抛出的注册错误，用完后注册成功。
    var registerErrors: [any Error] = []
    var startCallError: (any Error)?
    var startCallGate: Gate?
    var answerError: (any Error)?

    init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    func emit(_ event: CallTransportEvent) {
        continuation.yield(event)
    }

    func count(_ predicate: (Call) -> Bool) -> Int { calls.filter(predicate).count }

    var registerCount: Int { count { $0 == .register } }

    var startedCallIDs: [String] {
        calls.compactMap { if case .startCall(_, let id) = $0 { id } else { nil } }
    }

    func register() async throws {
        calls.append(.register)
        if !registerErrors.isEmpty { throw registerErrors.removeFirst() }
    }

    func unregister() async { calls.append(.unregister) }

    /// `prepareIncoming` 收到的 callID（单独记，不混进 `calls`，免得改动已有用例的断言）。
    private(set) var preparedCallIDs: [String] = []

    func prepareIncoming(callID: String) async { preparedCallIDs.append(callID) }

    func startCall(to number: String, callID: String) async throws {
        calls.append(.startCall(number: number, callID: callID))
        await startCallGate?.wait()
        if let startCallError { throw startCallError }
    }

    func answer(callID: String) async throws {
        calls.append(.answer(callID))
        if let answerError { throw answerError }
    }

    func end(callID: String, reason: TransportHangupReason) async throws {
        calls.append(.end(callID, reason))
    }

    func setMuted(_ muted: Bool, callID: String) { calls.append(.setMuted(muted, callID)) }

    func sendDTMF(_ digits: String, callID: String) async throws { calls.append(.dtmf(digits, callID)) }

    func audioSessionDidChange(isActive: Bool) { calls.append(.audioSession(isActive)) }
}

// MARK: - 系统界面

struct SystemRefused: Error {}

@MainActor
final class FakeSystemUI: SystemCallUI {
    enum Report: Hashable {
        case incoming(String, PeerID?)
        case peerUpdated(String, PeerID)
        case outgoingStarted(String, PeerID)
        case outgoingConnecting(String)
        case connected(String)
        case answering(String)
        case muted(String, Bool)
        case ended(String, CallEndReason)
    }

    let actions: AsyncStream<SystemCallAction>
    private let continuation: AsyncStream<SystemCallAction>.Continuation
    private(set) var reports: [Report] = []
    var incomingError: (any Error)?
    var incomingGate: Gate?
    var outgoingError: (any Error)?

    init() {
        (actions, continuation) = AsyncStream.makeStream()
    }

    func send(_ action: SystemCallAction) { continuation.yield(action) }

    var endedReports: [Report] {
        reports.filter { if case .ended = $0 { true } else { false } }
    }

    var incomingReports: [Report] {
        reports.filter { if case .incoming = $0 { true } else { false } }
    }

    func reportIncoming(callID: String, peer: PeerID?) async throws {
        reports.append(.incoming(callID, peer))
        await incomingGate?.wait()
        if let incomingError { throw incomingError }
    }

    func reportPeerUpdated(callID: String, peer: PeerID) { reports.append(.peerUpdated(callID, peer)) }

    func reportOutgoingStarted(callID: String, peer: PeerID) async throws {
        reports.append(.outgoingStarted(callID, peer))
        if let outgoingError { throw outgoingError }
    }

    func reportOutgoingConnecting(callID: String) { reports.append(.outgoingConnecting(callID)) }
    func reportConnected(callID: String) { reports.append(.connected(callID)) }
    func reportAnswering(callID: String) { reports.append(.answering(callID)) }
    /// `reportAnswerSent` 收到的 callID（单独记，不混进 `reports`）。
    private(set) var answerSentIDs: [String] = []
    func reportAnswerSent(callID: String) { answerSentIDs.append(callID) }
    func reportMuted(callID: String, isMuted: Bool) { reports.append(.muted(callID, isMuted)) }
    func reportEnded(callID: String, reason: CallEndReason) { reports.append(.ended(callID, reason)) }
}

struct RouteFailure: Error {}

@MainActor
final class FakeAudioRoute: AudioRouteControlling {
    private(set) var history: [Bool] = []
    private(set) var audioSessionHistory: [Bool] = []
    var shouldFail = false

    func audioSessionDidChange(isActive: Bool) { audioSessionHistory.append(isActive) }

    func setSpeakerEnabled(_ enabled: Bool) throws {
        if shouldFail { throw RouteFailure() }
        history.append(enabled)
    }
}

// MARK: - mock SIP 信令

final class FakeMockSIPSignaling: MockSIPSignaling {
    enum Call: Hashable {
        case dial(String, String)
        case answer(String)
        case hangup(String)
        case dtmf(String, String)
    }

    private let state = Mutex<(calls: [Call], dialResult: CallRecord.Result?)>(([], nil))

    var calls: [Call] { state.withLock { $0.calls } }

    func setDialResult(_ result: CallRecord.Result?) {
        state.withLock { $0.dialResult = result }
    }

    func mockDial(to number: String, callID: String) async throws -> CallRecord {
        let result = state.withLock { s in
            s.calls.append(.dial(number, callID))
            return s.dialResult
        }
        return CallRecord(id: callID, peer: number, direction: .outgoing, startTimestamp: 0, result: result)
    }

    func mockAnswer(callID: String) async throws { state.withLock { $0.calls.append(.answer(callID)) } }
    func mockHangup(callID: String) async throws { state.withLock { $0.calls.append(.hangup(callID)) } }
    func mockSendDTMF(callID: String, digits: String) async throws {
        state.withLock { $0.calls.append(.dtmf(callID, digits)) }
    }
}
