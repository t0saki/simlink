import Foundation
import SimlinkCalls
import SimlinkCore
import SimlinkMedia
import Synchronization

/// 走网关通话通道（docs/transport.md 第 6 节）的 `CallTransport`：一通电话一条 WebSocket，
/// 信令和 G.711 μ-law 音频都在上面；密封模式（配对链接带 `k`）下整条通道是 Noise 密文，明文模式（6.6）直连网关。
///
/// 和 `CallManager` 的对应关系：
/// - **没有注册**（6 节开头）。`register()` 不碰网络、立即返回（只在密封凭据坏了时抛 `.unauthorized`）；
///   `unregister()` 是空操作。`registrationState`（经 `.registrationChanged` 报给 `CallManager`）表示
///   "最近一次通话通道能不能连上 home"：第一次 `register()` 时报 `.registered`，某通电话在宽限期内一直连不上时
///   报 `.failed`，之后任何一通连上了再报回 `.registered`。界面可以据此提示"语音服务未连接"，但它不会挡住呼叫。
/// - 来电：`prepareIncoming(callID:)` 连通道、发 `attach`；home 回 `ringing` 时发 `.incomingInvite`，
///   回 `ended` / `error` 时发 `.ended`。
/// - 去电：`startCall` 在 `dial` 发出后返回；`dialing` 不单独上报，`alerting` → `.remoteRinging`，`active` → `.connected`。
/// - 接听：`answer` 在 `answer` 消息交给网络栈之后返回（不等 `active`），通道还没对上时排队到对上为止。
/// - 挂断：通道上发 `hangup`；通道不通时（正在接回）如果给了 `fallback`，改调 HTTP 的 `hangup` / `reject`（api.md 3.8）。
/// - 结束原因：`state ended` 的 `result` 和 `error` 的 `code` 按 `TransportEndCause.callChannel(…)` 映射；
///   断线后宽限期（10 秒）内没接回报 `.callChannelLost()`。来电振铃中、还没点接听时例外：home 照常振铃（6.4），
///   这里一直重连到 home 报结束或本机挂断（上限 `CallChannelTiming.ringingHold`）。
///
/// 音频：每通电话建一个 `VoiceEngine`（`Configuration.makeEngine`）。下行音频从通道一收到就送进引擎的抖动缓冲
/// （音频会话激活前也送，缓冲只留最近约 200 ms）；`audioSessionDidChange(isActive: true)` 时启动引擎，
/// 之后每 20 ms 一帧上行；静音时引擎照常发 μ-law 静音帧。通话结束时停掉并丢弃引擎。
/// 逐帧的处理都在每通电话自己的串行队列上，不经过主 actor。
///
/// 录音：把 `recordingSink`（通常是 `SimlinkMedia.RecordingWriter`）设上，引擎就把双方混好的声音交给它；
/// 设为 nil 停止。设置对当前通话立即生效，之后的通话也沿用，直到改掉。
@MainActor
public final class GatewayCallTransport: CallTransport {
    public struct Configuration: Sendable {
        public var timing: CallChannelTiming
        public var socketFactory: any CallSocketFactory
        public var scheduler: any CallScheduler
        /// 每通电话调用一次。默认：真机 `VoiceProcessingEngine`，模拟器和 macOS 上 `LoopbackVoiceEngine`。
        public var makeEngine: @Sendable () -> any VoiceEngine

        public init(
            timing: CallChannelTiming = CallChannelTiming(),
            socketFactory: any CallSocketFactory = NWCallSocketFactory(),
            scheduler: any CallScheduler = DispatchCallScheduler(),
            makeEngine: @escaping @Sendable () -> any VoiceEngine = GatewayCallTransport.makeDefaultEngine
        ) {
            self.timing = timing
            self.socketFactory = socketFactory
            self.scheduler = scheduler
            self.makeEngine = makeEngine
        }
    }

    public let events: AsyncStream<CallTransportEvent>
    public private(set) var registrationState: TransportRegistrationState = .unregistered
    /// 系统音频会话现在是不是为通话激活着。最后一通结束时清零：上一通的 `didDeactivate` 可能晚到（或者
    /// provider 被重置时根本不来），不能让下一通在振铃时就凭旧状态启动引擎、打开麦克风。
    public private(set) var isAudioSessionActive = false
    /// 网关确认这台设备的凭据已失效（通话通道连不上、HTTP 接口也回 401，明文和密封模式都适用）时调用一次。
    /// app 据此立刻回到配对界面：密封模式下事件流不会回 401，不能只等它发现。
    public var onCredentialsRejected: (@MainActor () -> Void)?
    /// 通话录音的去处（双方混音，8 kHz 单声道 Int16，在引擎的泵队列上调用）。nil 表示不录。
    public var recordingSink: (any RecordingSink)? {
        didSet { links.values.forEach { $0.setRecordingSink(recordingSink) } }
    }

    private let continuation: AsyncStream<CallTransportEvent>.Continuation
    private let linkEvents: AsyncStream<CallLinkEvent>.Continuation
    private let consumer = TaskHolder()
    private let credentials: Credentials
    private let fallback: (any GatewayClient)?
    private let configuration: Configuration
    /// 还没收尾的通话通道，按小写 callID。正常情况下最多一通在用，外加一通正在挂断收尾的。
    private var links: [String: CallLink] = [:]
    private var hasReportedRegistration = false
    /// 网关明确说过凭据无效（明文模式下通道升级失败、HTTP 接口回 401）。之后 `register()` 抛 `.unauthorized`。
    private var credentialsRejected = false

    /// - Parameters:
    ///   - credentials: 决定通道地址、模式（有 Noise 密钥就是密封模式）和明文模式的 Bearer token。
    ///   - fallback: 通道不通时用来挂断 / 拒接的 HTTP 客户端（api.md 3.8 的兜底）。nil 时只靠 home 的 10 秒超时。
    public init(credentials: Credentials, fallback: (any GatewayClient)? = nil, configuration: Configuration = Configuration()) {
        self.credentials = credentials
        self.fallback = fallback
        self.configuration = configuration
        (events, continuation) = AsyncStream.makeStream()
        let (linkStream, linkContinuation) = AsyncStream<CallLinkEvent>.makeStream()
        linkEvents = linkContinuation
        consumer.set(Task { [weak self] in
            for await event in linkStream {
                guard let self else { return }
                self.handle(event)
            }
        })
    }

    deinit {
        // 还没收尾的 link 随字典一起释放，各自在 deinit 里关连接、停引擎。
        consumer.cancel()
        linkEvents.finish()
        continuation.finish()
    }

    /// 真机上用语音处理音频单元；没有真实音频硬件的环境（模拟器、macOS 测试）用回环引擎。
    public nonisolated static func makeDefaultEngine() -> any VoiceEngine {
        #if os(iOS) && !targetEnvironment(simulator)
        VoiceProcessingEngine()
        #else
        LoopbackVoiceEngine()
        #endif
    }

    // MARK: - CallTransport：注册（通话通道没有注册）

    public func register() async throws {
        if credentials.isSealed {
            do {
                _ = try credentials.sealedKeys()
            } catch {
                // 只有一把密钥或格式不对：凭据坏了，重连多少次也握不了手，只能重新配对。
                throw GatewayError.unauthorized
            }
        }
        if credentialsRejected { throw GatewayError.unauthorized }
        guard !hasReportedRegistration else { return }
        hasReportedRegistration = true
        if registrationState != .registered { setRegistration(.registered) }
    }

    public func unregister() async {}

    // MARK: - CallTransport：通话

    public func prepareIncoming(callID: String) async {
        let id = callID.lowercased()
        guard links[id] == nil else { return }
        CallTransportLog.transport.info("来电连通道 \(id.prefix(8), privacy: .public)")
        let link = makeLink(id, role: .incoming)
        link.start()
        if isAudioSessionActive { link.setAudioActive(true) }
    }

    public func startCall(to number: String, callID: String) async throws {
        let id = callID.lowercased()
        guard links[id] == nil else { return }
        CallTransportLog.transport.info("去电连通道 \(id.prefix(8), privacy: .public) → \(LogRedaction.number(number), privacy: .public)")
        let link = makeLink(id, role: .outgoing(number: number))
        if isAudioSessionActive { link.setAudioActive(true) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            link.start { continuation.resume(with: $0) }
        }
    }

    public func answer(callID: String) async throws {
        guard let link = links[callID.lowercased()] else {
            throw GatewayError.server(status: 404, code: "not_found", message: "")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            link.answer { continuation.resume(with: $0) }
        }
    }

    public func end(callID: String, reason: TransportHangupReason) async throws {
        let id = callID.lowercased()
        guard let link = links[id] else { return }
        callEnded(id)
        let delivered = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            link.hangUp(reason) { continuation.resume(returning: $0) }
        }
        guard !delivered, let fallback else { return }
        // 通道不通（正在接回、还没连上）：走 HTTP 兜底，免得 home 那边多响 / 多占线 10 秒。
        CallTransportLog.transport.info("通道不通，改用 HTTP 结束 \(id.prefix(8), privacy: .public)")
        switch reason {
        case .declined, .busy: try await fallback.rejectCall(id: id)
        case .normal: try await fallback.hangUpCall(id: id)
        }
    }

    public func setMuted(_ muted: Bool, callID: String) {
        links[callID.lowercased()]?.setMuted(muted)
    }

    public func sendDTMF(_ digits: String, callID: String) async throws {
        guard let link = links[callID.lowercased()] else { throw CallLink.channelDown }
        let error: (any Error)? = await withCheckedContinuation { continuation in
            link.sendDTMF(digits) { continuation.resume(returning: $0) }
        }
        if let error { throw error }
    }

    public func audioSessionDidChange(isActive: Bool) {
        isAudioSessionActive = isActive
        links.values.forEach { $0.setAudioActive(isActive) }
    }

    // MARK: - 内部

    /// 一通电话结束了（本机挂断，或 home / 通道报了结束）。它是最后一通的话，音频会话的旧状态不再适用：
    /// 清掉，下一通等自己的 `didActivate` 再启动引擎。在结束的那一刻清，而不是等 link 收尾（挂断后最多还要等
    /// `hangupLinger`），免得把下一通已经到了的 `didActivate` 也清掉。
    private func callEnded(_ callID: String) {
        guard links.keys.allSatisfy({ $0 == callID }) else { return }
        isAudioSessionActive = false
    }

    /// 正在用的通话通道（测试用）。
    func link(for callID: String) -> CallLink? {
        links[callID.lowercased()]
    }

    private func makeLink(_ callID: String, role: CallLink.Role) -> CallLink {
        let engine = configuration.makeEngine()
        engine.recordingSink = recordingSink
        let events = linkEvents
        let link = CallLink(
            callID: callID, role: role, credentials: credentials,
            socketFactory: configuration.socketFactory, scheduler: configuration.scheduler,
            timing: configuration.timing, engine: engine,
            emit: { events.yield($0) }
        )
        links[callID] = link
        return link
    }

    private func handle(_ event: CallLinkEvent) {
        switch event {
        case .transport(let event):
            if case .ended(let callID, _) = event { callEnded(callID) }
            continuation.yield(event)
        case .reachability(let reachable):
            if reachable {
                hasReportedRegistration = true
                if registrationState != .registered { setRegistration(.registered) }
            } else {
                setRegistration(.failed(Self.unreachableDescription))
            }
        case .finished(let callID, let id):
            if let link = links[callID], ObjectIdentifier(link) == id { links[callID] = nil }
        case .upgradeFailed(let callID, let id):
            verifyCredentials(callID: callID, link: id)
        }
    }

    /// 通道在发出 `attach` / `dial` 之前就断了：明文模式下 Network.framework 不给升级应答的状态码，分不出 401 和连不上；
    /// 密封模式下网关对撤销了的设备密钥握手后直接关通道，也不回 401（transport.md 4.2）。就用 HTTP 接口问一次
    /// （api.md 1.1，密封模式下经 `x` 通道，只有密封响应里面的 401 算数）。回 401 说明凭据已失效：这通立刻结束
    /// （不再白等 10 秒宽限期），之后的 `register()` 抛 `.unauthorized`，`CallManager` 按"需要重新配对"显示。
    /// 别的结果什么也不做，link 照常重连。
    private func verifyCredentials(callID: String, link id: ObjectIdentifier) {
        guard let fallback else { return }
        Task { [weak self] in
            do {
                _ = try await fallback.status()
            } catch GatewayError.unauthorized {
                guard let self else { return }
                CallTransportLog.transport.error("通话通道连不上，HTTP 接口也回 401：凭据已失效")
                let firstRejection = !self.credentialsRejected
                self.credentialsRejected = true
                self.setRegistration(.failed(readableUnauthorized))
                if let link = self.links[callID], ObjectIdentifier(link) == id { link.credentialsRejected() }
                if firstRejection { self.onCredentialsRejected?() }
            } catch {}
        }
    }

    private func setRegistration(_ state: TransportRegistrationState) {
        registrationState = state
        continuation.yield(.registrationChanged(state))
    }

    private var readableUnauthorized: String {
        if case .failed(let text) = TransportEndCause.callChannelUnauthorized() { return text }
        return ""
    }

    /// "通话中断"的同一句文案（SimlinkCalls 里已有本地化）。
    private static var unreachableDescription: String {
        if case .failed(let text) = TransportEndCause.callChannelLost() { return text }
        return ""
    }
}

/// 持有一个长期任务，自身释放时取消它（`@MainActor` 类的 deinit 只能碰 Sendable 的 let）。
final class TaskHolder: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)

    func set(_ newTask: Task<Void, Never>) {
        task.withLock { $0 = newTask }
    }

    func cancel() {
        task.withLock { $0 }?.cancel()
    }

    deinit { cancel() }
}
