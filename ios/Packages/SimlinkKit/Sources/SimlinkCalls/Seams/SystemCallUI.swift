import Foundation

// 系统通话界面（CallKit）的抽象。以后接 CallKit 时只需写一个实现这个协议的适配器。
// 这一轮没有 CallKit，用 `InAppCallUI`：来电界面由 app 自己画。

/// 系统通话界面发回来的用户动作。
public enum SystemCallAction: Hashable, Sendable {
    case answer(callID: String)
    /// 挂断；来电振铃中等同拒接。
    case end(callID: String)
    case setMuted(callID: String, isMuted: Bool)
    /// 系统键盘按下的 DTMF。
    case playDTMF(callID: String, digits: String)
    /// CallKit 激活了音频会话，这时才能开始收发语音。
    case audioSessionActivated
    case audioSessionDeactivated
}

/// 对 CallKit 的抽象。所有调用都在主线程。
///
/// `callID` 一律是小写 UUID 字符串（服务端的 `call_id`）。CallKit 适配器直接用
/// `UUID(uuidString: callID)` 作为 CXCall 的 UUID，这样 VoIP 推送、事件流、SIP 三路说的是同一通。
///
/// `CallManager` 对重复动作是幂等的：适配器把 app 内界面触发的动作（`reportAnswering`、
/// `reportMuted`）转成 CXTransaction 后，再从 `actions` 流回来的同一动作会被忽略。
/// DTMF 不是幂等的，所以 app 内按键不会通知适配器。
@MainActor
public protocol SystemCallUI: AnyObject {
    /// 系统界面的用户动作。只有一个消费者（`CallManager`）。
    var actions: AsyncStream<SystemCallAction> { get }

    /// 报告来电。系统可能因勿扰、屏蔽、频率限制拒绝，这时抛错，`CallManager` 会让服务端拒掉这通。
    /// `peer` 为 nil 表示号码还不知道，稍后用 `reportPeerUpdated` 补上。
    func reportIncoming(callID: String, peer: PeerID?) async throws
    /// 补上或更新来电号码。
    func reportPeerUpdated(callID: String, peer: PeerID)
    /// 报告去电开始。CallKit 可能拒绝（比如系统正在通话），这时抛错，通话以失败结束。
    func reportOutgoingStarted(callID: String, peer: PeerID) async throws
    /// 报告接通（去电对应 `reportOutgoingCall(with:connectedAt:)`）。
    func reportConnected(callID: String)
    /// 用户在 app 内点了接听。
    func reportAnswering(callID: String)
    /// 用户在 app 内切换了静音。
    func reportMuted(callID: String, isMuted: Bool)
    /// 报告通话结束。每通已报告的电话恰好调用一次。
    /// `reason.isLocallyInitiated` 为 true 时表示是本机结束的（含系统界面发来的 `.end`）。
    func reportEnded(callID: String, reason: CallEndReason)
}

/// 不接系统界面的空实现：来电界面由 app 自己画，系统不会拒绝任何来电，也不会发来动作。
@MainActor
public final class InAppCallUI: SystemCallUI {
    public let actions: AsyncStream<SystemCallAction>
    // 持有 continuation 让流保持打开，否则消费者会立刻收到结束。
    private let continuation: AsyncStream<SystemCallAction>.Continuation

    public init() {
        (actions, continuation) = AsyncStream.makeStream()
    }

    public func reportIncoming(callID: String, peer: PeerID?) async throws {}
    public func reportPeerUpdated(callID: String, peer: PeerID) {}
    public func reportOutgoingStarted(callID: String, peer: PeerID) async throws {}
    public func reportConnected(callID: String) {}
    public func reportAnswering(callID: String) {}
    public func reportMuted(callID: String, isMuted: Bool) {}
    public func reportEnded(callID: String, reason: CallEndReason) {}
}
