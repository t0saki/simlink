import Foundation

// app 与网关小服务之间的接口契约。HTTP 实现见 `HTTPGatewayClient`，
// 线上格式见仓库根目录 docs/api.md，参考实现见 mock-gateway/。

/// 面向 app 的全部 HTTPS 接口（除配对外都带 `Authorization: Bearer <token>`）。
public protocol GatewayClient: Sendable {
    func config() async throws -> GatewayConfig
    func status() async throws -> GatewayStatus

    /// 增量拉取变更。`since` 首次传 `SyncPage.initialCursor`。
    /// 游标失效（服务端重置过）时抛 `GatewayError.cursorExpired`，调用方应清空本地库后从头同步。
    func sync(since: String, limit: Int) async throws -> SyncPage

    /// 发短信。`clientID` 是幂等键：同一个键重复提交只会发出一条，返回同一条消息。
    func sendMessage(to peer: PeerID, body: String, clientID: String) async throws -> Message
    func deleteMessage(id: String) async throws
    func markThreadRead(peer: PeerID, upToTimestamp: Int64) async throws
    /// 删会话里 `ts ≤ upToTimestamp` 的消息（调用方传本地见过的最后一条的 `ts`）。
    /// 带界限是为了离线删除晚到时不误删之后的新消息。
    func deleteThread(peer: PeerID, upToTimestamp: Int64) async throws

    func markCallsSeen(upToTimestamp: Int64) async throws
    func call(id: String) async throws -> CallRecord
    /// 来电唤醒并完成 SIP 注册后调用。服务端这时才让 Asterisk 把电话呼过来。
    func callReady(id: String) async throws -> CallReadyResponse
    /// 在 SIP 通话建立之前拒接。
    func rejectCall(id: String) async throws
    /// 让网关结束这通（任何阶段）；不存在或已结束也算成功。
    /// 只用于 app 找不到自己的 SIP 会话时兜底，正常挂断仍走 SIP BYE（docs/api.md 3.8）。
    func hangUpCall(id: String) async throws

    func updateDevice(_ info: DeviceInfo) async throws
    /// 解除配对，token 立即失效。
    func unpair() async throws
}

public enum CallReadyResponse: Hashable, Sendable {
    /// 来电还在振铃，INVITE 随后就到。
    case ringing
    /// 对方已经挂断或通话已被处理。
    case ended(CallRecord.Result?)
    /// 这通还在，但已经过了振铃：本机接听后网关回 `active`。不认识的、不是 `ended` 的阶段（以后的网关）也归到这里。
    case inProgress
}

public enum GatewayError: Error, Hashable, Sendable {
    /// 401：token 无效或已被撤销，需要重新配对。
    case unauthorized
    /// 410：同步游标失效。
    case cursorExpired
    /// 503 `modem_offline`：模块不在线。
    case modemOffline
    /// 409 `busy`：模块正在通话中。
    case busy
    /// 其他带 `{"error":{"code","message"}}` 的业务错误。
    case server(status: Int, code: String, message: String)
    /// 连不上、超时等传输层错误。可以重试。
    case transport(String)
    /// 响应不是预期的格式。
    case decoding(String)

    /// 这个错误换个时间重试有没有可能成功。408（反代超时）、429（限流）也算（docs/api.md 1.4）。
    public var isRetryable: Bool {
        switch self {
        case .transport, .modemOffline, .busy: true
        case .server(let status, _, _): status >= 500 || status == 408 || status == 429
        case .unauthorized, .cursorExpired, .decoding: false
        }
    }

    /// app 认识的错误码（docs/api.md 1.4）对应的说明，按界面语言给出。不认识的返回 nil：
    /// 这时才回退显示服务端的 `message`（它只供日志和兜底，语言由服务端决定）。
    ///
    /// `local_storage` 不是服务端的码，是同步引擎在本地库出错时自己用的。
    public static func message(forCode code: String, in language: AppLanguage = .current) -> String? {
        switch code {
        case "bad_request", "bad_json": localized("请求无效", in: language)
        case "bad_code": localized("配对码无效或已过期", in: language)
        case "too_long": localized("短信太长", in: language)
        case "unauthorized": localized("设备授权已失效，需要重新配对", in: language)
        case "emergency_blocked": localized("网关不允许拨打紧急号码", in: language)
        case "not_found": localized("要找的内容已不存在", in: language)
        case "busy": localized("模块正在通话中", in: language)
        case "call_ended": localized("通话已结束", in: language)
        case "conflict": localized("和网关上的状态冲突", in: language)
        case "cursor_expired": localized("同步记录已失效", in: language)
        case "rate_limited": localized("请求太频繁，请稍后重试", in: language)
        case "internal": localized("网关内部出错", in: language)
        case "modem_offline": localized("模块不在线", in: language)
        case "local_storage": localized("本地数据库出错", in: language)
        default: nil
        }
    }
}

// MARK: - 事件流

/// 网关的实时事件（`GET /v1/stream`，SSE）。只是提示，权威数据永远来自 `/v1/sync`。
public enum GatewayEvent: Hashable, Sendable {
    /// 事件流连上了。收到后应立刻同步一次，补上断线期间的变更。
    case connected
    case disconnected
    /// 有新的变更，该同步了。`seq` 是服务端当前的最大序号。
    case syncHint(seq: Int64?)
    case modem(ModemStatus)
    /// 一通进行中的电话状态变了（来电振铃、接通、结束）。
    /// app 在前台时靠它发现来电，不依赖 VoIP 推送先到。
    case call(CallRecord)
    /// 仅 mock：模拟 SIP 一侧发来的信令。
    case mockSIP(MockSIPEvent)
}

/// 单条事件流连接的多路分发。实现负责断线重连（指数退避）。
public protocol GatewayEventSource: Sendable {
    /// 订阅事件。流一直存续到订阅方取消；连接状态变化通过 `.connected` / `.disconnected` 送达。
    func subscribe() -> AsyncStream<GatewayEvent>
}

// MARK: - 仅用于开发：mock 的假 SIP 通道

/// mock 网关模拟的 SIP 一侧发来的信令。真实环境里这些由 SIP 栈产生。
public enum MockSIPEvent: Hashable, Sendable {
    /// 服务端把来电呼过来了（相当于收到 INVITE）。
    case invite(callID: String)
    /// 去电：对方开始振铃（180）。
    case ringing(callID: String)
    /// 去电：对方接听（200）。
    case answered(callID: String)
    /// 对方挂断，或通话因其他原因结束（BYE / CANCEL / 4xx）。
    case ended(callID: String, result: CallRecord.Result?)
}

/// 在没有真实 SIP 栈时，由 `SimulatedCallTransport` 用来和 mock 网关走完通话流程。
/// 对应 mock 的 `/mock/sip/*` 接口，**不属于真实服务端的接口**。
public protocol MockSIPSignaling: Sendable {
    /// 发起去电（相当于发 INVITE）。`callID` 由 app 生成，真实环境里放在 INVITE 的自定义头里。
    func mockDial(to number: String, callID: String) async throws -> CallRecord
    /// 接听来电（相当于回 200）。
    func mockAnswer(callID: String) async throws
    /// 挂断或取消（相当于 BYE / CANCEL）。
    func mockHangup(callID: String) async throws
    /// 通话中发 DTMF。
    func mockSendDTMF(callID: String, digits: String) async throws
}
