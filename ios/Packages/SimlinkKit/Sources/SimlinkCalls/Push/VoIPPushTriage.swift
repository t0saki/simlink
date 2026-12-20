import Foundation

/// 收到 VoIP 推送时 app 处于什么状态。
public enum VoIPPushReadiness: Hashable, Sendable {
    /// 已配对，会话和 `CallManager` 都在。
    case ready
    /// 没有配对（或正在解除配对）。
    case notPaired
    /// 凭据暂时读不出来（设备重启后还没解锁过），不知道有没有配对。
    case unavailable
}

/// 收到 VoIP 推送后，在回调返回之前必须决定的事。
public enum VoIPPushDecision: Hashable, Sendable {
    /// 交给 `CallManager`。`preReport` 为真时先同步向系统预报告，再由 `CallManager` 认领。
    case handOff(VoIPCallPush, preReport: Bool)
    /// 系统里已经有这通（事件流先到了），什么都不用再报。
    case alreadyReported
    /// 系统要求报告、但这里处理不了：报告一通再立刻结束。`callID` 为 nil 时随便生成一个。
    case reportAndEnd(callID: String?, peer: PeerID?, reason: CallEndReason)
    /// 系统不要求报告，也处理不了：忽略。
    case ignore
}

/// `CallManager` 处理完之后还要做的事。
public enum VoIPPushFollowUp: Hashable, Sendable {
    case none
    /// 预报告没被认领，结束它。
    case endPreReport(CallEndReason)
}

/// "收到推送 → 该怎么报"的纯决策，不碰系统框架。
///
/// 硬规则（PKPushRegistry.h）：`mustReport` 为真时无论如何都要向 CallKit 报告一通；为假时可以不报。
public enum VoIPPushTriage {
    public static func decide(
        _ payload: VoIPCallPush.ParseResult,
        mustReport: Bool,
        readiness: VoIPPushReadiness,
        systemHasCall: (String) -> Bool
    ) -> VoIPPushDecision {
        switch payload {
        case .malformed(let callID):
            guard mustReport else { return .ignore }
            if let callID, systemHasCall(callID) { return .alreadyReported }
            return .reportAndEnd(callID: callID, peer: nil, reason: .failed(localized("来电推送无法识别")))

        case .call(let push):
            if systemHasCall(push.callID) { return .alreadyReported }
            switch readiness {
            case .ready:
                return .handOff(push, preReport: mustReport)
            case .notPaired:
                return mustReport ? .reportAndEnd(callID: push.callID, peer: nil, reason: .failed(localized("未配对"))) : .ignore
            case .unavailable:
                // 真来电，只是接不了：按未接报告，用户至少能在"最近通话"里看到是谁打来的。
                return mustReport ? .reportAndEnd(callID: push.callID, peer: push.peer, reason: .missed) : .ignore
            }
        }
    }

    /// - Parameter managerIsHandling: `CallManager.isHandling(callID:)`。为真时这通会由它认领，不能结束。
    public static func followUp(
        _ outcome: IncomingCallOutcome, preReported: Bool, managerIsHandling: Bool
    ) -> VoIPPushFollowUp {
        guard preReported else { return .none }
        switch outcome {
        case .reported, .rejectedBySystem, .expired:
            // 都已经经过 `SystemCallUI.reportIncoming`，预报告被认领了。
            return .none
        case .duplicate:
            return managerIsHandling ? .none : .endPreReport(.missed)
        case .rejectedBusy:
            return .endPreReport(.missed)
        }
    }
}
