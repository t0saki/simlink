import Foundation

/// 把一条 VoIP 推送落到 CallKit 和 `CallManager` 上。由 app 的 PushKit 代理在主线程调用。
///
/// `handle` 本身是同步的：必须报告的那次 CallKit 报告在它返回前就已发出，
/// 不依赖之后某个 Task 什么时候被调度。
@MainActor
public final class VoIPPushCoordinator {
    /// 推送到达时的 app 状态。`.ready` 带上当前会话的 `CallManager`。
    public enum Context {
        case ready(CallManager)
        case notPaired
        case unavailable

        var readiness: VoIPPushReadiness {
            switch self {
            case .ready: .ready
            case .notPaired: .notPaired
            case .unavailable: .unavailable
            }
        }
    }

    private let reporter: any IncomingCallPreReporting
    private let context: @MainActor () -> Context
    private let makeCallID: @MainActor () -> String
    /// 交给 `CallManager` 之前调用：app 在后台时要先把事件流等连起来，INVITE 才收得到。
    public var onHandOff: (@MainActor (VoIPCallPush) -> Void)?

    public init(
        reporter: any IncomingCallPreReporting,
        makeCallID: @escaping @MainActor () -> String = { UUID().uuidString.lowercased() },
        context: @escaping @MainActor () -> Context
    ) {
        self.reporter = reporter
        self.makeCallID = makeCallID
        self.context = context
    }

    /// 处理一条推送。`completion` 是 PushKit 的完成回调，所有报告都结束后才调用，且只调用一次。
    public func handle(
        _ payload: VoIPCallPush.ParseResult,
        mustReport: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        let context = context()
        let reporter = reporter
        let decision = VoIPPushTriage.decide(
            payload, mustReport: mustReport, readiness: context.readiness,
            systemHasCall: { reporter.hasCall(callID: $0) })
        CallsLog.push.info("VoIP 推送：mustReport=\(mustReport, privacy: .public) → \(Self.describe(decision), privacy: .public)")

        switch decision {
        case .ignore, .alreadyReported:
            completion()

        case .reportAndEnd(let callID, let peer, let reason):
            reporter.reportAndEnd(callID: callID ?? makeCallID(), peer: peer, reason: reason, completion: completion)

        case .handOff(let push, let preReport):
            guard case .ready(let manager) = context else {
                // decide 只在 ready 时给出 handOff；这里只为让编译器满意，仍守住硬规则。
                if preReport {
                    reporter.reportAndEnd(callID: push.callID, peer: push.peer, reason: .failed(localized("会话不可用")), completion: completion)
                } else {
                    completion()
                }
                return
            }
            if preReport { reporter.preReportIncoming(callID: push.callID, peer: push.peer) }
            onHandOff?(push)
            Task {
                let outcome = await manager.reportIncoming(
                    callID: push.callID, from: push.peer, startTimestamp: push.startTimestamp,
                    mustReport: mustReport)
                let followUp = VoIPPushTriage.followUp(
                    outcome, preReported: preReport,
                    managerIsHandling: manager.isHandling(callID: push.callID))
                if case .endPreReport(let reason) = followUp {
                    reporter.endUnclaimedPreReport(callID: push.callID, reason: reason)
                }
                completion()
            }
        }
    }

    private static func describe(_ decision: VoIPPushDecision) -> String {
        switch decision {
        case .handOff(let push, let preReport): "交给通话管理 \(push.callID.prefix(8))\(preReport ? "（已预报告）" : "")"
        case .alreadyReported: "系统里已有这通"
        case .reportAndEnd(let callID, _, let reason): "报告后立即结束 \(callID?.prefix(8) ?? "新 ID")：\(reason)"
        case .ignore: "忽略"
        }
    }
}
