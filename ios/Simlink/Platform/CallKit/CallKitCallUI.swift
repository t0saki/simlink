import CallKit
import Foundation
import SimlinkCalls
import SimlinkCore
import os

// CallKit 适配器：把 `CallManager` 的 `SystemCallUI` 调用翻成 CXProvider / CXCallController，
// 把系统界面上的操作（CXAction）翻回 `SystemCallAction`。
// CXProvider / CXCallController 藏在下面两个小协议后面，单元测试用假对象。

/// 发给系统的来电信息。只是 CXCallUpdate 里用到的部分，方便测试比较。
struct CallKitCallUpdate: Equatable {
    /// 规范化后的号码（作为 `.phoneNumber` 类型的 handle，系统据此按通讯录显示人名）。nil 表示没有号码可给。
    var handle: String?
    /// 没有号码时显示的名字。有号码时为 nil，让系统自己查通讯录。
    var callerName: String?

    init(peer: PeerID?) {
        switch peer {
        case let peer? where !peer.isEmpty:
            handle = peer
            callerName = nil
        case let peer?:
            // 隐藏号码：叫法和 app 内一致（"未知号码"）。
            handle = nil
            callerName = Peer(peer).displayNumber
        case nil:
            // 来电先于号码到达（还在向网关补查），稍后用 reportPeerUpdated 补上。
            handle = nil
            callerName = localized("Simlink 来电")
        }
    }
}

/// 向系统发起的请求（经 CXCallController）。
enum CallKitRequest: Equatable {
    case start(UUID, handle: String)
    case answer(UUID)
    case end(UUID)
    case setMuted(UUID, Bool)
}

/// 系统交给 provider 代理执行的动作。
enum CallKitProviderAction: Equatable {
    case start(UUID)
    case answer(UUID)
    case end(UUID)
    case setMuted(UUID, Bool)
    case playDTMF(UUID, String)
    /// 保持、合并等不支持的动作。
    case unsupported
}

/// 对一个 CXAction 的应答。每个动作恰好应答一次。
struct CallKitActionResponder {
    let fulfill: @MainActor () -> Void
    let fail: @MainActor () -> Void
}

/// CXProvider 里用到的部分。回调都在主线程。
@MainActor
protocol CallKitProviding: AnyObject {
    func reportNewIncomingCall(with uuid: UUID, update: CallKitCallUpdate, completion: @escaping @MainActor (CallKitFailure?) -> Void)
    func reportCall(with uuid: UUID, updated update: CallKitCallUpdate)
    func reportCall(with uuid: UUID, endedAt date: Date?, reason: CXCallEndedReason)
    func reportOutgoingCall(with uuid: UUID, startedConnectingAt date: Date?)
    func reportOutgoingCall(with uuid: UUID, connectedAt date: Date?)
}

/// CXCallController 里用到的部分。回调都在主线程。
@MainActor
protocol CallKitControlling: AnyObject {
    func request(_ request: CallKitRequest, completion: @escaping @MainActor (CallKitFailure?) -> Void)
}

/// CallKit 返回的错误，只留域和码（可跨线程传，日志里也只记这些）。
struct CallKitFailure: Error, Equatable, Sendable {
    let domain: String
    let code: Int

    init(domain: String, code: Int) {
        self.domain = domain
        self.code = code
    }

    init(_ error: any Error) {
        let ns = error as NSError
        self.init(domain: ns.domain, code: ns.code)
    }

    /// 系统按勿扰、专注、共享限制等把来电静默过滤了（用户没看到），区别于屏蔽名单等明确的拒绝（CXError.h）。
    var isSilentFilter: Bool {
        guard domain == CXErrorDomainIncomingCall else { return false }
        let silent: [CXErrorCodeIncomingCallError.Code] = [
            .filteredByDoNotDisturb, .filteredDuringRestrictedSharingMode, .filteredBySensitiveParticipants,
        ]
        return silent.contains { $0.rawValue == code }
    }

    /// 适配器自己判定的失败（不是系统给的）。
    static let invalidCallID = CallKitFailure(domain: "Simlink.CallKit", code: 1)
    static let reset = CallKitFailure(domain: "Simlink.CallKit", code: 2)
    static let alreadyReported = CallKitFailure(domain: "Simlink.CallKit", code: 3)
}

@MainActor
final class CallKitCallUI: SystemCallUI, IncomingCallPreReporting {
    private static let log = Logger(subsystem: AppLog.subsystem, category: "callkit")

    /// 系统里的一通电话。
    private final class Call {
        let direction: CallRecord.Direction
        var peer: PeerID?
        /// 来电：`CallManager` 已经通过 `reportIncoming` 接手。预报告的在被认领之前为 false。
        var isClaimed: Bool
        /// 系统对 reportNewIncomingCall 的答复；nil 表示还没答复。去电恒为成功。
        var reportResult: Result<Void, CallKitFailure>?
        var reportWaiters: [CheckedContinuation<Void, any Error>] = []
        /// 还没应答的接听动作，以及它的 CXAction UUID（超时时对得上）。接听请求发给服务端后（或接通时）应答。
        var pendingAnswer: (actionID: UUID, responder: CallKitActionResponder)?
        var isConnected = false
        /// 接听请求已经发给服务端（`reportAnswerSent`）。
        var isAnswerSent = false
        /// 去电：等系统执行我们请求的 CXStartCallAction。
        var awaitingStartAction = false
        /// 本机结束、已请求 CXEndCallAction：系统随后执行它时不再转给 `CallManager`。
        var isEndingLocally = false

        init(direction: CallRecord.Direction, peer: PeerID?, isClaimed: Bool) {
            self.direction = direction
            self.peer = peer
            self.isClaimed = isClaimed
        }

        var reportFailed: Bool {
            if case .failure? = reportResult { true } else { false }
        }
    }

    private let provider: any CallKitProviding
    private let controller: any CallKitControlling
    /// 把音频会话配成通话用的类别。每次向系统报告来电、请求去电之前同步调用：
    /// 系统随后激活会话时类别已经对了，`didActivate` 才会可靠地到来（Apple DTS 给的做法）。
    private let prepareAudioSession: @MainActor () -> Void
    private var calls: [UUID: Call] = [:]
    private var continuation: AsyncStream<SystemCallAction>.Continuation?

    init(
        provider: any CallKitProviding,
        controller: any CallKitControlling,
        prepareAudioSession: @escaping @MainActor () -> Void = {}
    ) {
        self.provider = provider
        self.controller = controller
        self.prepareAudioSession = prepareAudioSession
    }

    /// 每次读取都换一条新流、结束旧的：适配器全进程只有一个，而每次配对都会建一个新的 `CallManager` 来接手。
    var actions: AsyncStream<SystemCallAction> {
        let (stream, continuation) = AsyncStream<SystemCallAction>.makeStream()
        self.continuation?.finish()
        self.continuation = continuation
        return stream
    }

    private func emit(_ action: SystemCallAction) {
        continuation?.yield(action)
    }

    /// 系统里（含还没答复的预报告）还没结束的通话数，供测试和日志用。
    var trackedCallCount: Int { calls.count }

    // MARK: - IncomingCallPreReporting

    func hasCall(callID: String) -> Bool {
        guard let uuid = UUID(uuidString: callID), let call = calls[uuid] else { return false }
        return !call.reportFailed
    }

    func preReportIncoming(callID: String, peer: PeerID?) {
        guard let uuid = UUID(uuidString: callID) else { return }
        // 上次被系统拒掉的同一通不算"已报告"，这次仍要报。
        if let existing = calls[uuid], !existing.reportFailed { return }
        reportToSystem(uuid, Call(direction: .incoming, peer: peer, isClaimed: false))
    }

    func endUnclaimedPreReport(callID: String, reason: CallEndReason) {
        guard let uuid = UUID(uuidString: callID), let call = calls[uuid], !call.isClaimed else { return }
        calls[uuid] = nil
        finishWaiters(call, orElse: .success(()))
        answerFailed(call)
        if !call.reportFailed {
            provider.reportCall(with: uuid, endedAt: nil, reason: Self.endedReason(for: reason))
        }
    }

    func reportAndEnd(
        callID: String, peer: PeerID?, reason: CallEndReason, completion: @escaping @MainActor () -> Void
    ) {
        // 调用方给的都是 UUID；万一不是也得报一通，用新的。
        let uuid = UUID(uuidString: callID) ?? UUID()
        if let existing = calls[uuid], !existing.reportFailed {
            completion()
            return
        }
        let provider = provider
        prepareAudioSession()
        provider.reportNewIncomingCall(with: uuid, update: CallKitCallUpdate(peer: peer)) { failure in
            if let failure {
                Self.log.error("补报来电被系统拒绝：\(failure.domain, privacy: .public) \(failure.code, privacy: .public)")
            } else {
                provider.reportCall(with: uuid, endedAt: nil, reason: Self.endedReason(for: reason))
            }
            completion()
        }
    }

    // MARK: - SystemCallUI：来电

    func reportIncoming(callID: String, peer: PeerID?) async throws {
        do {
            try await claimOrReportIncoming(callID: callID, peer: peer)
        } catch let failure as CallKitFailure where failure.isSilentFilter {
            throw SystemCallUIError.filteredSilently
        }
    }

    private func claimOrReportIncoming(callID: String, peer: PeerID?) async throws {
        guard let uuid = UUID(uuidString: callID) else { throw CallKitFailure.invalidCallID }
        if let call = calls[uuid] {
            // 推送回调里已经预报告过：认领它，不再报第二次。
            guard call.direction == .incoming, !call.isClaimed else { throw CallKitFailure.alreadyReported }
            call.isClaimed = true
            if let peer, peer != call.peer {
                call.peer = peer
                provider.reportCall(with: uuid, updated: CallKitCallUpdate(peer: peer))
            }
            try await waitForReport(uuid, call)
            return
        }
        let call = Call(direction: .incoming, peer: peer, isClaimed: true)
        reportToSystem(uuid, call)
        try await waitForReport(uuid, call)
    }

    func releaseIncoming(callID: String) {
        endUnclaimedPreReport(callID: callID, reason: .missed)
    }

    func reportPeerUpdated(callID: String, peer: PeerID) {
        guard let (uuid, call) = lookUp(callID) else { return }
        call.peer = peer
        provider.reportCall(with: uuid, updated: CallKitCallUpdate(peer: peer))
    }

    func reportAnswering(callID: String) {
        guard let (uuid, _) = lookUp(callID) else { return }
        request(.answer(uuid))
    }

    // MARK: - SystemCallUI：去电

    func reportOutgoingStarted(callID: String, peer: PeerID) async throws {
        guard let uuid = UUID(uuidString: callID), calls[uuid] == nil else { throw CallKitFailure.invalidCallID }
        let call = Call(direction: .outgoing, peer: peer, isClaimed: true)
        call.reportResult = .success(())
        call.awaitingStartAction = true
        calls[uuid] = call
        prepareAudioSession()
        let failure: CallKitFailure? = await withCheckedContinuation { continuation in
            controller.request(.start(uuid, handle: peer)) { continuation.resume(returning: $0) }
        }
        if let failure {
            Self.log.error("系统拒绝了去电：\(failure.domain, privacy: .public) \(failure.code, privacy: .public)")
            if calls[uuid] === call { calls[uuid] = nil }
            throw failure
        }
    }

    func reportOutgoingConnecting(callID: String) {
        guard let (uuid, call) = lookUp(callID), call.direction == .outgoing else { return }
        provider.reportOutgoingCall(with: uuid, startedConnectingAt: nil)
    }

    // MARK: - SystemCallUI：通话中

    func reportConnected(callID: String) {
        guard let (uuid, call) = lookUp(callID) else { return }
        call.isConnected = true
        switch call.direction {
        case .outgoing:
            provider.reportOutgoingCall(with: uuid, connectedAt: nil)
        case .incoming:
            // 一般已经在 reportAnswerSent 时应答过了；没走那一步的实现在这里兜底。
            fulfillPendingAnswer(call)
        }
    }

    func reportAnswerSent(callID: String) {
        guard let (_, call) = lookUp(callID), call.direction == .incoming else { return }
        // 接听请求已经发给服务端：现在就应答接听动作，系统随即激活音频会话，和服务端让模块接听同时进行
        // （transport.md 6.2）。在此之前不应答：系统界面会显示已接通，其实通道还没对上。
        call.isAnswerSent = true
        fulfillPendingAnswer(call)
    }

    func reportMuted(callID: String, isMuted: Bool) {
        guard let (uuid, _) = lookUp(callID) else { return }
        request(.setMuted(uuid, isMuted))
    }

    func reportEnded(callID: String, reason: CallEndReason) {
        guard let (uuid, call) = lookUp(callID) else { return }
        answerFailed(call)
        finishWaiters(call, orElse: .success(()))
        if call.reportFailed {
            calls[uuid] = nil
            return
        }
        if reason.isLocallyInitiated {
            // 本机结束的走 CXEndCallAction，系统"最近通话"才会记成本机挂断而不是对方挂断。
            call.isEndingLocally = true
            controller.request(.end(uuid)) { [weak self] failure in
                guard let failure, let self else { return }
                Self.log.error("请求结束通话失败：\(failure.domain, privacy: .public) \(failure.code, privacy: .public)")
                if self.calls[uuid] === call { self.calls[uuid] = nil }
                self.provider.reportCall(with: uuid, endedAt: nil, reason: .remoteEnded)
            }
        } else {
            calls[uuid] = nil
            provider.reportCall(with: uuid, endedAt: nil, reason: Self.endedReason(for: reason))
        }
    }

    // MARK: - 系统发来的动作

    /// 执行一个 CXAction。每条路径都恰好 fulfill 或 fail 一次（接听留到接听请求发出、接通或结束时）。
    func perform(_ action: CallKitProviderAction, actionID: UUID, responder: CallKitActionResponder) {
        switch action {
        case .start(let uuid):
            guard let call = calls[uuid], call.direction == .outgoing, call.awaitingStartAction else {
                // 不是我们发起的去电（不经 app 的入口），拒绝：去电只走 app 的统一入口。
                responder.fail()
                return
            }
            call.awaitingStartAction = false
            provider.reportCall(with: uuid, updated: CallKitCallUpdate(peer: call.peer))
            responder.fulfill()

        case .answer(let uuid):
            guard let call = calls[uuid], call.direction == .incoming, !call.reportFailed else {
                responder.fail()
                return
            }
            if call.isConnected || call.isAnswerSent {
                responder.fulfill()
                return
            }
            call.pendingAnswer?.responder.fail()
            call.pendingAnswer = (actionID, responder)
            emit(.answer(callID: Self.callID(uuid)))

        case .end(let uuid):
            if let call = calls[uuid] {
                calls[uuid] = nil
                answerFailed(call)
                finishWaiters(call, orElse: .success(()))
                if !call.isEndingLocally { emit(.end(callID: Self.callID(uuid))) }
            }
            // 结束一通不认识的电话也是无害的。
            responder.fulfill()

        case .setMuted(let uuid, let muted):
            guard calls[uuid] != nil else {
                responder.fail()
                return
            }
            emit(.setMuted(callID: Self.callID(uuid), isMuted: muted))
            responder.fulfill()

        case .playDTMF(let uuid, let digits):
            let valid = String(digits.filter { "0123456789*#".contains($0) })
            guard calls[uuid] != nil, !valid.isEmpty else {
                responder.fail()
                return
            }
            emit(.playDTMF(callID: Self.callID(uuid), digits: valid))
            responder.fulfill()

        case .unsupported:
            responder.fail()
        }
    }

    /// 系统判定某个动作超时，已经替我们失败了，不能再应答它。
    func actionTimedOut(actionID: UUID) {
        for (uuid, call) in calls where call.pendingAnswer?.actionID == actionID {
            call.pendingAnswer = nil
            calls[uuid] = nil
            finishWaiters(call, orElse: .success(()))
            // 头文件只说超时"可能"结束这通：自己补报失败，系统已结束的话这句无害。
            provider.reportCall(with: uuid, endedAt: nil, reason: .failed)
            // 用户点的是接听：让 CallManager 按失败收尾，不能当成挂断（那会按拒接处理）。
            emit(.answerTimedOut(callID: Self.callID(uuid)))
        }
    }

    /// 系统重置了 provider：所有通话都已不在，不需要再应答任何动作。
    func providerDidReset() {
        Self.log.notice("CallKit 已重置，结束全部通话")
        let all = calls
        calls.removeAll()
        for (uuid, call) in all {
            call.pendingAnswer = nil
            finishWaiters(call, orElse: .failure(.reset))
            if !call.isEndingLocally { emit(.end(callID: Self.callID(uuid))) }
        }
    }

    func audioSessionDidActivate() { emit(.audioSessionActivated) }
    func audioSessionDidDeactivate() { emit(.audioSessionDeactivated) }

    // MARK: - 内部

    private func reportToSystem(_ uuid: UUID, _ call: Call) {
        calls[uuid] = call
        prepareAudioSession()
        provider.reportNewIncomingCall(with: uuid, update: CallKitCallUpdate(peer: call.peer)) { [weak self] failure in
            guard let self else { return }
            if let failure {
                Self.log.error("系统拒绝了来电：\(failure.domain, privacy: .public) \(failure.code, privacy: .public)")
                // 认领者还要拿到这个错误；没被认领的留给 endUnclaimedPreReport 收掉。
                if call.isClaimed, self.calls[uuid] === call { self.calls[uuid] = nil }
            }
            if call.reportResult == nil {
                call.reportResult = failure.map { .failure($0) } ?? .success(())
            }
            self.finishWaiters(call, orElse: .success(()))
        }
    }

    private func waitForReport(_ uuid: UUID, _ call: Call) async throws {
        if let result = call.reportResult {
            if case .failure = result, calls[uuid] === call { calls[uuid] = nil }
            try result.get()
            return
        }
        try await withCheckedThrowingContinuation { call.reportWaiters.append($0) }
    }

    /// 唤醒等系统答复的认领者。系统已答复就用它的答复，否则用 `fallback`。
    private func finishWaiters(_ call: Call, orElse fallback: Result<Void, CallKitFailure>) {
        let waiters = call.reportWaiters
        call.reportWaiters.removeAll()
        let delivered = (call.reportResult ?? fallback).mapError { $0 as any Error }
        for waiter in waiters { waiter.resume(with: delivered) }
    }

    private func fulfillPendingAnswer(_ call: Call) {
        call.pendingAnswer?.responder.fulfill()
        call.pendingAnswer = nil
    }

    private func answerFailed(_ call: Call) {
        call.pendingAnswer?.responder.fail()
        call.pendingAnswer = nil
    }

    private func lookUp(_ callID: String) -> (UUID, Call)? {
        guard let uuid = UUID(uuidString: callID), let call = calls[uuid] else { return nil }
        return (uuid, call)
    }

    private func request(_ request: CallKitRequest) {
        controller.request(request) { failure in
            guard let failure else { return }
            Self.log.error("CallKit 请求失败：\(failure.domain, privacy: .public) \(failure.code, privacy: .public)")
        }
    }

    /// CallKit 的 UUID 转回服务端口径的小写 call_id。
    static func callID(_ uuid: UUID) -> String { uuid.uuidString.lowercased() }

    /// 结束原因 → 系统"最近通话"里的口径。本机结束的一般走 CXEndCallAction，这里只是兜底。
    static func endedReason(for reason: CallEndReason) -> CXCallEndedReason {
        switch reason {
        case .remoteHangUp, .remoteBusy: .remoteEnded
        case .missed, .noAnswer: .unanswered
        case .answeredElsewhere: .answeredElsewhere
        case .failed: .failed
        case .localHangUp, .cancelled, .declined: .remoteEnded
        }
    }
}
