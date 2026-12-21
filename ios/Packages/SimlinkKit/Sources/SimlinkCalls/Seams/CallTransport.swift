import Foundation

// 通话传输层的抽象（最初按 SIP 栈设计，所以名字里有 INVITE、注册）。
// 真实实现是 SimlinkCallTransport 的 `GatewayCallTransport`（docs/transport.md 第 6 节的通话通道）。
// callID 一律是小写 UUID 字符串（服务端的 `call_id`）。

/// 注册状态。通话通道没有注册：`GatewayCallTransport` 用它表示"最近一次能不能连上 home"。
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

/// 对通话传输层的抽象。所有调用都在主线程。
///
/// 现有两种实现：`SimulatedCallTransport`（mock 网关的假信令，开发用）和
/// `SimlinkCallTransport.GatewayCallTransport`（docs/transport.md 第 6 节的通话通道）。
/// 名字里的"INVITE""注册"沿用 SIP 的叫法，对通话通道的含义见各方法的说明。
///
/// 同一时刻最多一通电话。实现不需要自己做呼叫状态机，只负责信令和媒体；
/// 状态判定、超时、去重都在 `CallManager` 里。
@MainActor
public protocol CallTransport: AnyObject {
    /// 事件流。只有一个消费者（`CallManager`），由实现在初始化时创建，存续到实现释放。
    var events: AsyncStream<CallTransportEvent> { get }

    /// 注册到 SIP 服务器，返回时已注册成功；已注册时应立即返回。失败抛错，由调用方决定是否重试。
    /// 没有注册概念的实现（通话通道）在这里立即返回，不应让调用方等网络。
    func register() async throws
    /// 注销。何时注销由 app 按前后台决定，`CallManager` 不会主动调用。
    func unregister() async

    /// 来电已经报告给系统、`CallManager` 准备调 `ready` 时调用，和 `ready` 并行。
    /// 通话通道的实现在这里连上通道、发 `attach`（transport.md 6.2）：应答 `ringing` 时发 `.incomingInvite`，
    /// 应答 `ended` / `error` 时发 `.ended`。要尽快返回（只是发起），结果一律走事件流。
    /// 同一 callID 重复调用是安全的。默认实现是空操作（SIP 栈的 INVITE 自己会来）。
    func prepareIncoming(callID: String) async

    /// 发起去电。`callID` 由 app 生成，需要随 INVITE 带给服务端（自定义头）。
    /// 返回表示请求已发出，后续进展通过事件流报告。
    func startCall(to number: String, callID: String) async throws
    /// 接听已收到 INVITE 的来电。接通后发 `.connected`。
    ///
    /// **返回表示接听请求已经发给服务端**（不必等接通）：`CallManager` 随即调
    /// `SystemCallUI.reportAnswerSent`，让系统界面立刻完成接听动作、激活音频会话，
    /// 和服务端让模块接听同时进行（transport.md 6.2）。发不出去时抛错。
    func answer(callID: String) async throws
    /// 挂断、取消去电或拒绝 INVITE。对已结束或不存在的通话应当是无害的空操作。
    func end(callID: String, reason: TransportHangupReason) async throws
    func setMuted(_ muted: Bool, callID: String)
    /// 发 DTMF（RFC 4733）。`digits` 已经过校验，只含 0-9 * #。
    func sendDTMF(_ digits: String, callID: String) async throws

    /// 系统音频会话激活或失效（CallKit 的 didActivate / didDeactivate）。
    /// 实现据此启停音频单元。
    func audioSessionDidChange(isActive: Bool)
}

extension CallTransport {
    public func prepareIncoming(callID: String) async {}
}

// MARK: - 通话通道的结果映射

extension TransportEndCause {
    /// 通话通道 `state` `ended` 带的 `result`（transport.md 6.2：取值同 api.md 3.6，另加 `answered_elsewhere`）。
    ///
    /// 选值使 `CallManager` 翻译出的结束原因和它按服务端通话记录（`call` 事件、`GET /v1/calls/{id}`）
    /// 得出的一致：两条路哪个先到都一样。
    /// - `answered_elsewhere`、`rejected`（另一台设备拒接）→ `.completedElsewhere`：来电显示"已在别处处理"，去电"无人接听"。
    /// - `missed` → `.noAnswer`：来电"未接"，去电"无人接听"。
    /// - `busy` → `.busy`：去电"对方忙"。
    /// - `answered`、`cancelled`、没有 result → `.remoteHangUp`：通话中是对方挂断，接通前的来电是未接。
    /// - `failed` 和不认识的值 → `.failed`。
    public static func callChannel(result: String?, in language: AppLanguage = .current) -> TransportEndCause {
        switch result {
        case "answered_elsewhere", "rejected": .completedElsewhere
        case "missed": .noAnswer
        case "busy": .busy
        case "answered", "cancelled", nil: .remoteHangUp
        default: .failed(localized("对端返回失败", in: language))
        }
    }

    /// 通话通道 `error` 的 `code`（transport.md 6.2，api.md 1.4、6.3）。`dial` / `attach` 被拒，home 随即关闭通道。
    /// - `not_found`、`call_ended`：这通已经没了（来电按未接，api.md 6.1 要点 3）→ `.remoteHangUp`。
    /// - `busy` 是**模块**正在通话（不是对方忙）、`modem_offline`、`emergency_blocked`、`bad_request`
    ///   和不认识的码 → `.failed`，带 app 自己的文案（不用服务端原文）。
    public static func callChannel(errorCode code: String, in language: AppLanguage = .current) -> TransportEndCause {
        switch code {
        case "not_found", "call_ended": .remoteHangUp
        default: .failed(GatewayError.message(forCode: code, in: language) ?? localized("对端返回失败", in: language))
        }
    }

    /// 通话通道断了、在宽限期内没能接回（transport.md 6.4），或者一开始就连不上。
    public static func callChannelLost(in language: AppLanguage = .current) -> TransportEndCause {
        .failed(localized("通话中断", in: language))
    }

    /// 网关不认这台设备的凭据了（明文通道的升级被 401 拒绝，api.md 1.1）：需要重新配对。
    public static func callChannelUnauthorized(in language: AppLanguage = .current) -> TransportEndCause {
        .failed(readableDescription(of: GatewayError.unauthorized, in: language))
    }
}
