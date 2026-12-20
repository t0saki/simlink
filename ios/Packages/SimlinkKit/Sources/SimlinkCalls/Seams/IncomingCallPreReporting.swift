import Foundation

/// VoIP 推送处理需要的、比 `SystemCallUI` 更底层的几个 CallKit 操作。真机上由同一个 CallKit 适配器实现。
///
/// `mustReport` 为真时系统要求在推送回调里**同步**报告来电，而 `CallManager.reportIncoming` 是异步的，
/// 中间可能隔着一次挂起。所以先在回调里"预报告"，之后 `CallManager` 经 `SystemCallUI.reportIncoming`
/// 报告同一个 callID 时由适配器认领这次预报告，不再重复报告。
@MainActor
public protocol IncomingCallPreReporting: AnyObject {
    /// 系统里是否已有这通（已报告或已预报告，且还没结束）。
    func hasCall(callID: String) -> Bool
    /// 立即（同步地）向系统报告一通来电，等 `CallManager` 认领。
    func preReportIncoming(callID: String, peer: PeerID?)
    /// 预报告没被认领（重复、忙）时结束它。已被认领或不存在时什么都不做。
    func endUnclaimedPreReport(callID: String, reason: CallEndReason)
    /// 向系统报告一通来电并立刻结束：处理不了、但系统要求必须报告的推送。
    /// 系统答复（无论成败）后调用 `completion`。
    func reportAndEnd(
        callID: String, peer: PeerID?, reason: CallEndReason,
        completion: @escaping @MainActor () -> Void
    )
}
