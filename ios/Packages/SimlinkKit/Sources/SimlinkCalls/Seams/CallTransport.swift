import Foundation

// SIP 栈的抽象。以后接 linphone 时只需写一个实现这个协议的适配器。
// callID 一律是小写 UUID 字符串；来电的 callID 来自 INVITE 里的自定义头。

/// SIP 注册状态。
public enum TransportRegistrationState: Hashable, Sendable {
    case unregistered
    case registering
    case registered
    /// 注册失败，附可读描述（不含账号密码）。
    case failed(String)
}

/// 主动结束一通 SIP 通话时的意图，决定发 BYE / CANCEL 还是用哪个状态码拒绝 INVITE。
public enum TransportHangupReason: Hashable, Sendable {
    /// 正常挂断或取消去电。
    case normal
    /// 拒接来电（603 Decline）。
    case declined
    /// 正在通话，拒绝第二通 INVITE（486 Busy Here）。
    case busy
}

/// SIP 一侧报告的结束原因。由 `CallManager` 结合当时的通话阶段翻译成 `CallEndReason`。
public enum TransportEndCause: Hashable, Sendable {
    /// 对方 BYE，或来电方在接听前 CANCEL。
    case remoteHangUp
    /// 486 / 600。
    case busy
    /// 603。
    case declined
    /// 408 / 480 / 487 之类的无人接听。
    case noAnswer
    /// 带 `Reason: ... "Call completed elsewhere"` 的 CANCEL。
    case completedElsewhere
    /// 本机主动结束后的确认。
    case localRequest
    /// 其他失败，附可读描述。
    case failed(String)
}

/// SIP 栈发出的事件。
public enum CallTransportEvent: Hashable, Sendable {
    case registrationChanged(TransportRegistrationState)
    /// 收到来电 INVITE。`callID` 取自 `X-Simlink-Call-ID` 头（转小写）。
    /// 没带这个头的 INVITE 由适配器自己回 603 拒掉，不上报（docs/api.md 6.1）。
    case incomingInvite(callID: String)
    /// 去电对方开始振铃（180/183）。
    case remoteRinging(callID: String)
    /// 媒体接通（去电 200 OK，或来电接听后 ACK）。
    case connected(callID: String)
    case ended(callID: String, cause: TransportEndCause)
}

/// 对 SIP 栈的抽象。所有调用都在主线程。
///
/// 同一时刻最多一通电话。实现不需要自己做呼叫状态机，只负责信令和媒体；
/// 状态判定、超时、去重都在 `CallManager` 里。
@MainActor
public protocol CallTransport: AnyObject {
    /// 事件流。只有一个消费者（`CallManager`），由实现在初始化时创建，存续到实现释放。
    var events: AsyncStream<CallTransportEvent> { get }

    /// 注册到 SIP 服务器，返回时已注册成功；已注册时应立即返回。失败抛错，由调用方决定是否重试。
    func register() async throws
    /// 注销。何时注销由 app 按前后台决定，`CallManager` 不会主动调用。
    func unregister() async

    /// 发起去电。`callID` 由 app 生成，需要随 INVITE 带给服务端（自定义头）。
    /// 返回表示请求已发出，后续进展通过事件流报告。
    func startCall(to number: String, callID: String) async throws
    /// 接听已收到 INVITE 的来电。接通后发 `.connected`。
    func answer(callID: String) async throws
    /// 挂断、取消去电或拒绝 INVITE。对已结束或不存在的通话应当是无害的空操作。
    func end(callID: String, reason: TransportHangupReason) async throws
    func setMuted(_ muted: Bool, callID: String)
    /// 发 DTMF（RFC 4733）。`digits` 已经过校验，只含 0-9 * #。
    func sendDTMF(_ digits: String, callID: String) async throws

    /// 系统音频会话激活或失效（CallKit 的 didActivate / didDeactivate）。
    /// linphone 在 CallKit 模式下需要据此启停音频单元。
    func audioSessionDidChange(isActive: Bool)
}
