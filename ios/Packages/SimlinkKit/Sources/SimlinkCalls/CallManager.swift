import Foundation
import Observation

/// app 里唯一的通话入口。界面直接观察 `current`。
///
/// 模块同一时刻只能有一通电话：没有呼叫等待、没有三方通话。所以这里只维护一通，
/// 通话中再来的电话直接拒掉。所有操作在任何阶段被调用都是安全的，不合时宜的调用是空操作。
///
/// 注册生命周期不归这里管：app 按前后台决定何时 `ensureRegistered()` / `unregisterIfIdle()`，
/// 这里只在来电和去电需要时确保已注册。
@MainActor
@Observable
public final class CallManager {
    /// 时序参数。默认值按慢速或有损链路的延迟估的。
    public struct Configuration: Sendable {
        /// 结束后 session 保留多久让界面显示"通话结束"。
        public var endedSessionLinger: Duration
        /// `callReady` 返回 ringing 后最多等 INVITE 多久。
        public var inviteTimeout: Duration
        /// 等 INVITE 期间多久查一次 `client.call(id:)` 兜底（事件流可能断了）。
        public var invitePollInterval: Duration
        /// 推送、对账来的来电，`startTimestamp` 距（按服务端时钟校正后的）现在超过这个值就当作过期，不再振铃。
        /// 事件流实时送达的来电不做这个判断。
        public var staleIncomingThreshold: Duration
        /// 还不知道服务端时钟偏差时，对账用的振铃窗口。宁可多响一下（ready 会告诉我们已结束），不能把真来电清掉。
        public var unknownSkewRingWindow: Duration
        /// 本地通话超过这么久没有任何迹象表明还活着时，来第二通之前先向服务端核对一次再决定是否拒接。
        public var liveCallRecheckInterval: Duration
        /// `register` / `callReady` 的最多尝试次数（含第一次）。
        public var setupAttempts: Int
        /// 两次尝试之间的间隔。
        public var setupRetryDelay: Duration

        public init(
            endedSessionLinger: Duration = .milliseconds(1500),
            inviteTimeout: Duration = .seconds(15),
            invitePollInterval: Duration = .seconds(3),
            staleIncomingThreshold: Duration = .seconds(60),
            unknownSkewRingWindow: Duration = .seconds(300),
            liveCallRecheckInterval: Duration = .seconds(5),
            setupAttempts: Int = 3,
            setupRetryDelay: Duration = .seconds(1)
        ) {
            self.endedSessionLinger = endedSessionLinger
            self.inviteTimeout = inviteTimeout
            self.invitePollInterval = invitePollInterval
            self.staleIncomingThreshold = staleIncomingThreshold
            self.unknownSkewRingWindow = unknownSkewRingWindow
            self.liveCallRecheckInterval = liveCallRecheckInterval
            self.setupAttempts = max(1, setupAttempts)
            self.setupRetryDelay = setupRetryDelay
        }
    }

    /// 当前通话。来电在 `SystemCallUI` 接受之后才出现；结束后保留 `endedSessionLinger` 再清空。
    public private(set) var current: CallSession?
    /// 有没有还没结束的通话（包括正在向系统报告、界面还看不到的来电）。为 false 时可以安全注销。
    public private(set) var hasLiveCall = false
    /// SIP 注册状态，来自 transport 的事件。
    public private(set) var registrationState: TransportRegistrationState = .unregistered

    /// 服务端时钟减本机时钟（秒）。app 用带 `server_ts` 的响应估算后设置（见 `clockOffset(serverTimestamp:sentAt:receivedAt:)`）；
    /// nil 表示还不知道。只用于判断推送、对账来的来电是否已过期。
    @ObservationIgnored public var serverClockOffset: TimeInterval?

    /// 每通已显示的电话结束时调用一次（在界面切到"已结束"的同时）。
    /// app 可以在这里触发同步通话记录，或在后台时注销。
    @ObservationIgnored public var onCallEnded: (@MainActor (CallSession) -> Void)?

    @ObservationIgnored private let client: any GatewayClient
    @ObservationIgnored private let transport: any CallTransport
    @ObservationIgnored private let systemUI: any SystemCallUI
    @ObservationIgnored private let audioRoute: any AudioRouteControlling
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let configuration: Configuration
    @ObservationIgnored private let availability: @MainActor () -> CallAvailability

    @ObservationIgnored private var state: CallState?
    /// 已经处理完的 callID，用来去重和拒掉迟到的 INVITE。只保留最近的一些。
    @ObservationIgnored private var handledCallIDs: [String] = []
    /// 正在等核对本地通话、还没决定接不接的来电。
    @ObservationIgnored private var pendingIncomingIDs: Set<String> = []
    @ObservationIgnored private let subscriptions = TaskBag()

    /// - Parameters:
    ///   - availability: 去电前的模块状态判断，通常读最近一次的 `ModemStatus`（见 `CallAvailability.init(_:)`）。
    ///   - now: 墙上时间，用于开始/接通时间和判断来电通知是否过期。
    public init(
        client: any GatewayClient,
        events: any GatewayEventSource,
        transport: any CallTransport,
        systemUI: any SystemCallUI,
        audioRoute: any AudioRouteControlling,
        clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Date = { Date() },
        configuration: Configuration = Configuration(),
        availability: @escaping @MainActor () -> CallAvailability = { .available }
    ) {
        self.client = client
        self.transport = transport
        self.systemUI = systemUI
        self.audioRoute = audioRoute
        self.clock = clock
        self.now = now
        self.configuration = configuration
        self.availability = availability

        // 同步订阅，保证 init 返回后发出的事件都不会丢。
        let gatewayEvents = events.subscribe()
        let transportEvents = transport.events
        let systemActions = systemUI.actions
        subscriptions.add(Task { [weak self] in
            for await event in gatewayEvents {
                guard let self else { return }
                self.handleGatewayEvent(event)
            }
        })
        subscriptions.add(Task { [weak self] in
            for await event in transportEvents {
                guard let self else { return }
                self.handleTransportEvent(event)
            }
        })
        subscriptions.add(Task { [weak self] in
            for await action in systemActions {
                guard let self else { return }
                self.handleSystemAction(action)
            }
        })
    }

    // MARK: - 注册钩子

    /// 确保 SIP 已注册（app 回到前台时调用）。
    public func ensureRegistered() async throws {
        try await transport.register()
    }

    /// 没有进行中的通话时注销 SIP（app 进后台时调用），返回是否真的注销了。
    /// 有通话时什么都不做，通话结束后可在 `onCallEnded` 里再调一次。
    @discardableResult
    public func unregisterIfIdle() async -> Bool {
        guard !hasLiveCall else { return false }
        await transport.unregister()
        return true
    }

    /// 这通电话是否正由这里处理（还没结束，或正在决定接不接）。
    /// VoIP 推送的处理据此判断：重复推送来的同一通会由这里向系统认领，不能被当成多余的补报结束掉。
    public func isHandling(callID: String) -> Bool {
        let id = callID.lowercased()
        if pendingIncomingIDs.contains(id) { return true }
        guard let s = state, s.session.id == id else { return false }
        return s.session.isLive
    }

    // MARK: - 去电

    /// 发起去电。前置检查不通过时抛 `CallStartError`，不建立 session；
    /// 之后的失败（注册、SIP、网关拒绝）都体现为 session 以 `.failed` 结束，不再抛错。
    /// - Parameter overrides: 用户看过提示后坚持要拨、已放行的检查。硬拦的（没有号码、正在通话）放行不了。
    @discardableResult
    public func startOutgoing(
        to peer: PeerID, allowing overrides: CallStartOverrides = []
    ) throws(CallStartError) -> CallSession {
        let info = Peer(peer)
        guard info.hasDialableNumber else { throw .noDialableNumber }
        if let state, state.session.isLive { throw .busy }

        // 以下只是推测，按放行顺序逐项提示：用户每确认一项，下一次调用就跳过它。
        if let kind = EmergencyNumbers.kind(peer), !overrides.contains(.emergencyNumber) {
            throw .emergencyNumber(kind)
        }
        if !info.isCallable, !overrides.contains(.likelyNotCallable) { throw .likelyNotCallable }
        switch availability() {
        case .available: break
        case .modemOffline where !overrides.contains(.modemOffline): throw .modemOffline
        case .volteUnavailable where !overrides.contains(.volteUnavailable): throw .volteUnavailable
        case .modemOffline, .volteUnavailable:
            CallsLog.manager.info("用户坚持在模块状态不佳时呼叫")
        }

        let callID = UUID().uuidString.lowercased()
        let s = CallState(session: CallSession(
            id: callID, peer: peer, direction: .outgoing, phase: .dialing, startedAt: now()
        ))
        s.isPresented = true
        install(s)
        CallsLog.manager.info("去电 \(shortID(callID), privacy: .public) → \(LogRedaction.number(peer), privacy: .public)")
        s.setupTask = Task { await self.runOutgoingSetup(s, number: peer) }
        return s.session
    }

    private func runOutgoingSetup(_ s: CallState, number: PeerID) async {
        let callID = s.session.id
        do {
            try await systemUI.reportOutgoingStarted(callID: callID, peer: number)
        } catch {
            finish(s, .failed(localized("系统拒绝了这通电话")))
            return
        }
        guard isLive(s) else { return }

        switch await attempt(s, retryIf: { _ in true }, { try await self.transport.register() }) {
        case nil: return
        case .failure(let error)?:
            finish(s, .failed(localized("无法连接语音服务（\(readableDescription(of: error))）")))
            return
        case .success?: break
        }

        do {
            s.startCallRequested = true
            try await transport.startCall(to: number, callID: callID)
        } catch {
            finish(s, .failed(readableDescription(of: error)))
            // 超时等情况下请求可能已经到了服务端、电话照常拨出；两边都收一下，免得留下没人管的通话。
            await endTransport(callID, .normal)
            await hangUpOnServer(callID)
            return
        }
        s.transportHasCall = true
        if isLive(s) {
            systemUI.reportOutgoingConnecting(callID: callID)
            if s.session.isMuted { transport.setMuted(true, callID: callID) }
        } else {
            // 请求在途时用户已经挂断：这时才能真正取消。
            await endTransport(callID, .normal)
        }
    }

    // MARK: - 来电

    /// 报告一通来自 VoIP 推送的来电（由 `VoIPPushCoordinator` 调用；事件流来的来电由这里自己处理）。
    ///
    /// 返回时已经向 `SystemCallUI` 报告完毕（PushKit 回调要等它返回再调 completion），
    /// 注册、`callReady`、等 INVITE 在后台继续。同一 callID 重复报告是安全的。
    ///
    /// 推送可能晚到，所以按校正后的时钟判断是否过期。
    /// - Parameter mustReport: `PKVoIPPushMetadata.mustReport`。过期时只有它为 true 才向系统补报一通再立刻结束；
    ///   为 false（app 在前台、已有通话、推送因网络晚到）时系统不要求报告，直接忽略。
    @discardableResult
    public func reportIncoming(
        callID: String, from peer: PeerID, startTimestamp: Int64, mustReport: Bool = true
    ) async -> IncomingCallOutcome {
        let request = IncomingRequest(
            callID: callID.lowercased(), peer: peer, startTimestamp: startTimestamp,
            staleAfter: configuration.staleIncomingThreshold.timeInterval, mustReport: mustReport,
            mayVerifyBusy: false
        )
        return await complete(admitIncoming(request))
    }

    /// 一次来电准入请求。来源不同，过期判断和"忙"的处理不同。
    private struct IncomingRequest {
        let callID: String
        let peer: PeerID
        let startTimestamp: Int64
        /// 超过这个年龄（秒，按服务端时钟）算过期；nil 表示不判断（事件流实时送达）。
        let staleAfter: TimeInterval?
        let mustReport: Bool
        /// 本地通话可能已过期时，能否先等一次网络核对再决定。推送路径不能等（要立刻报告 CallKit）。
        let mayVerifyBusy: Bool
    }

    private enum Admission {
        case duplicate
        case busy(callID: String)
        /// 本地那通很久没有动静，先核对它还在不在，再重新判断这通。
        case verifyFirst(CallState, IncomingRequest)
        case expired(callID: String, peer: PeerID, mustReport: Bool)
        case admitted(CallState)
    }

    /// 同步的准入判断。必须在第一个 await 之前完成，保证紧随其后的事件能找到这通电话。
    private func admitIncoming(_ request: IncomingRequest) -> Admission {
        let callID = request.callID
        if let s = state, s.session.id == callID {
            fillPeerIfUnknown(s, peer: request.peer)
            return .duplicate
        }
        if handledCallIDs.contains(callID) || pendingIncomingIDs.contains(callID) { return .duplicate }
        if let s = state, s.session.isLive {
            if request.mayVerifyBusy, needsRecheck(s) { return .verifyFirst(s, request) }
            return .busy(callID: callID)
        }

        if let staleAfter = request.staleAfter, incomingAge(request.startTimestamp) > staleAfter {
            remember(callID)
            return .expired(callID: callID, peer: request.peer, mustReport: request.mustReport)
        }

        let s = CallState(session: CallSession(
            id: callID, peer: request.peer, direction: .incoming, phase: .incomingRinging,
            startedAt: localDate(serverTimestamp: request.startTimestamp)
        ))
        install(s)
        return .admitted(s)
    }

    private func complete(_ admission: Admission) async -> IncomingCallOutcome {
        switch admission {
        case .duplicate:
            return .duplicate
        case .busy(let callID):
            CallsLog.manager.info("通话中又来一通 \(shortID(callID), privacy: .public)，拒掉")
            remember(callID)
            // 推送回调里可能已为它预报告（比如事件流先到、核对期间推送才到），不收掉的话系统界面会一直响。
            systemUI.releaseIncoming(callID: callID)
            rejectOnServer(callID)
            return .rejectedBusy
        case .verifyFirst(let live, let request):
            pendingIncomingIDs.insert(request.callID)
            CallsLog.manager.info("来电 \(shortID(request.callID), privacy: .public) 时本地通话久无动静，先核对")
            await verifyLive(live)
            pendingIncomingIDs.remove(request.callID)
            let retry = IncomingRequest(
                callID: request.callID, peer: request.peer, startTimestamp: request.startTimestamp,
                staleAfter: request.staleAfter, mustReport: request.mustReport, mayVerifyBusy: false
            )
            return await complete(admitIncoming(retry))
        case .expired(let callID, let peer, let mustReport):
            CallsLog.manager.info("来电通知已过期 \(shortID(callID), privacy: .public)")
            // PushKit 只在 mustReport 时要求报告（PKPushRegistry.h）；那时补报一通再立刻结束，否则不打扰用户。
            if mustReport {
                try? await systemUI.reportIncoming(callID: callID, peer: peer)
                systemUI.reportEnded(callID: callID, reason: .missed)
            }
            return .expired
        case .admitted(let s):
            return await present(s)
        }
    }

    /// 向系统报告来电；成功后界面才能看到，并开始注册、callReady。
    private func present(_ s: CallState) async -> IncomingCallOutcome {
        let callID = s.session.id
        let reportedPeer = s.session.peer
        do {
            try await systemUI.reportIncoming(callID: callID, peer: reportedPeer)
        } catch SystemCallUIError.filteredSilently {
            // 勿扰、专注模式：用户没看到来电，不能记成拒接。用 hangup 让服务端记未接、照常发未接来电通知（3.8）。
            CallsLog.manager.info("来电被系统静默过滤 \(shortID(callID), privacy: .public)，按未接结束")
            remember(callID)
            if !s.session.phase.isEnded { s.session.phase = .ended(.missed) }
            discard(s)
            Task { await self.hangUpOnServer(callID) }
            return .rejectedBySystem
        } catch {
            CallsLog.manager.info("系统拒绝了来电 \(shortID(callID), privacy: .public)")
            remember(callID)
            if s.inviteReceived {
                Task { await self.endTransport(callID, .declined) }
            } else {
                rejectOnServer(callID)
            }
            if !s.session.phase.isEnded { s.session.phase = .ended(.declined) }
            discard(s)
            return .rejectedBySystem
        }

        if let reason = s.session.phase.endReason {
            // 报告期间已经结束（比如对方挂了），补报结束，不显示。
            systemUI.reportEnded(callID: callID, reason: reason)
            discard(s)
            return .reported
        }

        s.isPresented = true
        publish()
        // 报告期间补到了号码（那时还没显示，`fillPeerIfUnknown` 不通知系统）：现在补给系统界面。
        if let peer = s.session.peer, peer != reportedPeer {
            systemUI.reportPeerUpdated(callID: callID, peer: peer)
        }
        CallsLog.manager.info("来电 \(shortID(callID), privacy: .public) 已报告")
        s.setupTask = Task { await self.runIncomingSetup(s) }
        return .reported
    }

    private func runIncomingSetup(_ s: CallState) async {
        let callID = s.session.id
        if s.inviteArrivedFirst {
            await lookUpPeer(s)
            return
        }

        switch await attempt(s, retryIf: { _ in true }, { try await self.transport.register() }) {
        case nil: return
        case .failure(let error)?:
            finish(s, .failed(localized("无法连接语音服务（\(readableDescription(of: error))）")))
            return
        case .success?: break
        }
        // INVITE 已经到了就不需要再告诉服务端"准备好了"。
        guard !s.inviteReceived else { return }

        // 通话通道（transport.md 6.2 的 attach）和 ready 并行：ready 只回答"这通是否还在"，
        // 通道对上之后由 transport 发 `.incomingInvite`。不等它返回。
        if !s.incomingPrepared {
            s.incomingPrepared = true
            Task { await self.transport.prepareIncoming(callID: callID) }
        }

        let retryable: (any Error) -> Bool = { ($0 as? GatewayError)?.isRetryable ?? true }
        switch await attempt(s, retryIf: retryable, { try await self.client.callReady(id: callID) }) {
        case nil:
            return
        case .failure(let error)?:
            if Self.meansCallIsGone(error) {
                // 服务端已经没有这通（重启丢了，或已结束）：按已结束处理，不算失败。
                CallsLog.manager.info("ready 时来电已不存在 \(shortID(callID), privacy: .public)")
                finish(s, endReason(serverResult: nil, for: s.session))
            } else if s.inviteReceived || s.session.phase != .incomingRinging {
                // ready 和通道并行，可能迟迟才失败（重试耗尽、响应解不开）。这时通道已经对上，或者用户已经点了接听：
                // 这个失败说明不了这通的死活，不能把可能正在通话的电话结束掉。结局交给通道（对不上时 transport
                // 会在宽限期后报结束）；还没对上的照常等 INVITE，有超时兜底。
                CallsLog.manager.info("ready 失败但来电已在接通，忽略 \(shortID(callID), privacy: .public)：\(readableDescription(of: error), privacy: .public)")
                if !s.inviteReceived { s.inviteWaitTask = Task { await self.waitForInvite(s) } }
            } else {
                finish(s, .failed(localized("无法接通来电（\(readableDescription(of: error))）")))
            }
        case .success(.ended(let result))?:
            finish(s, endReason(serverResult: result, for: s.session))
        case .success(.ringing)?, .success(.inProgress)?:
            // inProgress：本机已经接听（迟到的 ready 回了 active），或者是不认识的、没结束的阶段。都说明这通还在。
            guard !s.inviteReceived else { return }
            s.inviteWaitTask = Task { await self.waitForInvite(s) }
        }
    }

    /// 等 INVITE：超时就失败；期间定时查一次通话状态兜底。
    private func waitForInvite(_ s: CallState) async {
        let callID = s.session.id
        var waited = Duration.zero
        while isLive(s), !s.inviteReceived {
            let remaining = configuration.inviteTimeout - waited
            if remaining <= .zero {
                CallsLog.manager.error("等 INVITE 超时 \(shortID(callID), privacy: .public)")
                finish(s, .failed(localized("来电没有接通")))
                return
            }
            let step = min(configuration.invitePollInterval, remaining)
            do { try await clock.sleep(for: step) } catch { return }
            waited += step
            guard isLive(s), !s.inviteReceived, waited < configuration.inviteTimeout else { continue }

            let record: CallRecord
            do {
                record = try await client.call(id: callID)
            } catch {
                // 服务端查不到这通了：INVITE 不会再来，不必等到超时。网络错误照常继续等。
                if isLive(s), !s.inviteReceived, Self.meansCallIsGone(error) {
                    finish(s, endReason(serverResult: nil, for: s.session))
                }
                continue
            }
            if isLive(s), !s.inviteReceived, let result = record.result {
                finish(s, endReason(serverResult: result, for: s.session))
            }
        }
    }

    /// 404 `not_found` 或 409 `call_ended`：服务端那边这通电话已经没了（docs/api.md 1.4、3.8）。
    private static func meansCallIsGone(_ error: any Error) -> Bool {
        switch error as? GatewayError {
        case .server(404, _, _)?, .server(409, "call_ended", _)?: true
        default: false
        }
    }

    /// INVITE 先于通知到达时，向网关补查号码；顺带发现已结束的情况。
    private func lookUpPeer(_ s: CallState) async {
        guard let record = try? await client.call(id: s.session.id) else { return }
        guard state === s else { return }
        fillPeerIfUnknown(s, peer: record.peer)
        if isLive(s), s.session.connectedAt == nil, let result = record.result {
            finish(s, endReason(serverResult: result, for: s.session))
        }
    }

    private func handleInvite(_ rawID: String) {
        let callID = rawID.lowercased()
        if let s = state, s.session.id == callID {
            if s.session.phase.isEnded {
                Task { await self.endTransport(callID, .declined) }
                return
            }
            guard !s.inviteReceived, s.session.direction == .incoming else { return }
            s.inviteReceived = true
            s.inviteWaitTask?.cancel()
            CallsLog.manager.info("收到 INVITE \(shortID(callID), privacy: .public)")
            if s.answerRequested { sendAnswer(s) }
            return
        }
        if handledCallIDs.contains(callID) {
            CallsLog.manager.info("迟到的 INVITE \(shortID(callID), privacy: .public)，拒掉")
            Task { await self.endTransport(callID, .declined) }
            return
        }
        if let s = state, s.session.isLive {
            CallsLog.manager.info("通话中收到另一个 INVITE \(shortID(callID), privacy: .public)，拒掉")
            remember(callID)
            Task { await self.endTransport(callID, .busy) }
            return
        }

        // INVITE 比来电通知先到（app 在前台时可能）：直接用它建立 session，号码稍后补。
        let s = CallState(session: CallSession(
            id: callID, peer: nil, direction: .incoming, phase: .incomingRinging, startedAt: now()
        ))
        s.inviteReceived = true
        s.inviteArrivedFirst = true
        install(s)
        Task { await self.present(s) }
    }

    // MARK: - 对账

    /// 和服务端对账，收掉本地或服务端的残留通话。app 在启动后首次同步、回前台同步、事件流每次重连同步之后调用。
    ///
    /// - 本地有通话：查服务端，已结束或已不存在就按服务端结果结束本地这通，其余记录不动。
    /// - 本地没有通话：`unfinished` 里还在振铃窗口内、没接通的来电重新振铃；
    ///   其余（去电、已接通、过期、本机已处理过的）让网关挂掉，不弹界面。
    /// - Parameter unfinished: 本地库里 `result == nil` 的通话记录（刚同步过的）。
    public func reconcile(unfinished: [CallRecord]) async {
        var checkedID: String?
        if let s = state, s.session.isLive {
            checkedID = s.session.id
            await verifyLive(s)
            if isLive(s) { return }
        }

        let records = unfinished
            .filter { $0.result == nil && $0.id.lowercased() != checkedID }
            .sorted { $0.startTimestamp > $1.startTimestamp }
        for record in records {
            let callID = record.id.lowercased()
            if state?.session.id == callID, state?.session.isLive == true { continue }
            if pendingIncomingIDs.contains(callID) { continue }

            let canRing = record.direction == .incoming && record.answerTimestamp == nil
                && !handledCallIDs.contains(callID) && !(state?.session.isLive ?? false)
                && incomingAge(record.startTimestamp) <= reconcileRingWindow
            if canRing {
                CallsLog.manager.info("对账：来电 \(shortID(callID), privacy: .public) 仍在振铃，重新报告")
                _ = await complete(admitIncoming(IncomingRequest(
                    callID: callID, peer: record.peer, startTimestamp: record.startTimestamp,
                    staleAfter: nil, mustReport: false, mayVerifyBusy: false
                )))
                continue
            }
            CallsLog.manager.info("对账：清掉残留通话 \(shortID(callID), privacy: .public)")
            remember(callID)
            await hangUpOnServer(callID)
        }
    }

    /// 由 `server_ts` 估算服务端时钟偏差（服务端减本机，秒）：假定服务端在请求往返的中点取的时间。
    public nonisolated static func clockOffset(serverTimestamp: Int64, sentAt: Date, receivedAt: Date) -> TimeInterval {
        let midpoint = sentAt.addingTimeInterval(receivedAt.timeIntervalSince(sentAt) / 2)
        return Date(millisecondsSince1970: serverTimestamp).timeIntervalSince(midpoint)
    }

    /// 向服务端核对本地这通是否还在；已结束（或已不存在）就按服务端结果结束本地，网络错误时保持现状。
    private func verifyLive(_ s: CallState) async {
        guard isLive(s) else { return }
        // 去电请求还在途时服务端可能还没建记录，查不到说明不了什么。
        if s.session.direction == .outgoing, !s.transportHasCall { return }
        let callID = s.session.id
        let result: CallRecord.Result?
        do {
            let record = try await client.call(id: callID)
            guard isLive(s) else { return }
            guard let ended = record.result else {
                s.confirmedAt = now()
                return
            }
            result = ended
        } catch {
            guard isLive(s), Self.meansCallIsGone(error) else { return }
            result = nil
        }
        CallsLog.manager.info("核对：服务端已结束 \(shortID(callID), privacy: .public)")
        let hadTransport = s.transportHasCall || s.inviteReceived
        finish(s, endReason(serverResult: result, for: s.session))
        // 本地 SIP 会话（如果还有）也收掉；对已结束的通话是空操作。
        if hadTransport { await endTransport(callID, .normal) }
    }

    private func needsRecheck(_ s: CallState) -> Bool {
        now().timeIntervalSince(s.confirmedAt) > configuration.liveCallRecheckInterval.timeInterval
    }

    /// 按服务端时钟算的来电已振铃时长（秒）。
    private func incomingAge(_ startTimestamp: Int64) -> TimeInterval {
        now().addingTimeInterval(serverClockOffset ?? 0).timeIntervalSince(Date(millisecondsSince1970: startTimestamp))
    }

    /// 对账时的振铃窗口：不知道时钟偏差就放宽，宁可多响一下也不清掉真来电。
    private var reconcileRingWindow: TimeInterval {
        serverClockOffset == nil
            ? configuration.unknownSkewRingWindow.timeInterval
            : configuration.staleIncomingThreshold.timeInterval
    }

    /// 服务端时间戳换算成本机时钟下的时间。
    private func localDate(serverTimestamp: Int64) -> Date {
        Date(millisecondsSince1970: serverTimestamp).addingTimeInterval(-(serverClockOffset ?? 0))
    }

    // MARK: - 用户操作

    /// 接听来电。INVITE 还没到时先记下，到了自动接听，期间显示"正在接通"。
    public func answer() {
        answer(fromSystem: false)
    }

    /// 拒接来电。只在振铃中有效；接通中或通话中请用 `hangUp()`。
    public func decline() {
        guard let s = presentedLiveState, s.session.phase == .incomingRinging else { return }
        rejectIncoming(s)
        finish(s, .declined)
    }

    /// 挂断。振铃中的来电等同拒接，接通前的去电等同取消。
    public func hangUp() {
        guard let s = presentedLiveState else { return }
        let callID = s.session.id
        switch s.session.phase {
        case .incomingRinging:
            rejectIncoming(s)
            finish(s, .declined)
        case .connecting:
            // 已点接听但还没接通。
            if s.inviteReceived {
                Task { await self.endTransport(callID, .normal) }
            } else {
                rejectOnServer(callID)
            }
            finish(s, .localHangUp)
        case .dialing, .remoteRinging:
            // `startCall` 在途（通道还在连、在握手）时也要告诉 transport：它据此不再发出呼叫请求，
            // 已经发出的就补一个挂断。还没调 `startCall` 的，去电流程看到已结束会自己停下。
            if s.transportHasCall || s.startCallRequested { Task { await self.endTransport(callID, .normal) } }
            finish(s, .cancelled)
        case .active:
            Task { await self.endTransport(callID, .normal) }
            finish(s, .localHangUp)
        case .ended:
            break
        }
    }

    /// 静音。只在通话没结束时有效；去电和已接听的来电会同步到 SIP 栈。
    public func setMuted(_ muted: Bool) {
        setMuted(muted, fromSystem: false)
    }

    /// 扬声器开关。路由切换失败时保持原状态。
    public func setSpeaker(_ on: Bool) {
        guard let s = presentedLiveState, s.session.isSpeakerOn != on else { return }
        do {
            try audioRoute.setSpeakerEnabled(on)
        } catch {
            CallsLog.manager.error("切换扬声器失败")
            return
        }
        s.session.isSpeakerOn = on
        publish()
    }

    /// 音频路由在 app 之外变了（系统通话界面、控制中心切了扬声器，或接上了耳机）：只同步界面状态，
    /// 不再回调 `AudioRouteControlling`——路由已经是这个样子了，再设一遍可能把用户刚选的输出改回去。
    public func audioRouteDidChange(isSpeakerOn on: Bool) {
        guard let s = presentedLiveState, s.session.isSpeakerOn != on else { return }
        s.session.isSpeakerOn = on
        publish()
    }

    /// 发 DTMF。只在通话中有效，只接受 0-9 * #；返回是否接受。按调用顺序发出。
    @discardableResult
    public func sendDTMF(_ digits: String) -> Bool {
        guard DTMF.isValid(digits), let s = presentedLiveState, s.session.phase == .active else { return false }
        s.session.dtmfDigits += digits
        publish()
        let callID = s.session.id
        let previous = s.dtmfTail
        s.dtmfTail = Task {
            await previous?.value
            do {
                try await self.transport.sendDTMF(digits, callID: callID)
            } catch {
                CallsLog.manager.error("DTMF 发送失败 \(shortID(callID), privacy: .public)")
            }
        }
        return true
    }

    private func answer(fromSystem: Bool) {
        guard let s = presentedLiveState, s.session.direction == .incoming,
              s.session.phase == .incomingRinging else { return }
        s.session.phase = .connecting
        s.answerRequested = true
        publish()
        if !fromSystem { systemUI.reportAnswering(callID: s.session.id) }
        if s.inviteReceived { sendAnswer(s) }
    }

    private func setMuted(_ muted: Bool, fromSystem: Bool) {
        guard let s = presentedLiveState, s.session.isMuted != muted else { return }
        s.session.isMuted = muted
        publish()
        if s.transportHasCall { transport.setMuted(muted, callID: s.session.id) }
        if !fromSystem { systemUI.reportMuted(callID: s.session.id, isMuted: muted) }
    }

    private func sendAnswer(_ s: CallState) {
        guard !s.answerSent else { return }
        s.answerSent = true
        let callID = s.session.id
        Task {
            do {
                try await self.transport.answer(callID: callID)
            } catch {
                if Self.meansCallIsGone(error) {
                    // 点接听的同时对方挂了：是未接，不是接听失败。
                    CallsLog.manager.info("接听时来电已结束 \(shortID(callID), privacy: .public)")
                    self.finish(s, self.endReason(serverResult: nil, for: s.session))
                    return
                }
                CallsLog.manager.error("接听失败 \(shortID(callID), privacy: .public)")
                self.finish(s, .failed(localized("接听失败（\(readableDescription(of: error))）")))
                // 超时时服务端可能已经接通，对方会听到一路静音；收掉它。
                await self.endTransport(callID, .normal)
                await self.hangUpOnServer(callID)
                return
            }
            guard self.isLive(s) else { return }
            s.transportHasCall = true
            // 接听请求已经发出：系统界面现在就可以完成接听、激活音频，不必等接通（transport.md 6.2）。
            if s.isPresented { self.systemUI.reportAnswerSent(callID: callID) }
            if s.session.isMuted { self.transport.setMuted(true, callID: callID) }
        }
    }

    /// 系统等接听超时：用户点的是接听，按失败结束，用 hangup 而不是 reject（服务端记未接，不让对方以为被拒）。
    private func answerTimedOut(_ s: CallState) {
        let callID = s.session.id
        CallsLog.manager.error("系统接听超时 \(shortID(callID), privacy: .public)")
        let hadTransport = s.inviteReceived
        finish(s, .failed(localized("接听超时")))
        Task {
            // 先让服务端按未接（或已接通）收尾，再收本地 SIP：反过来的话本地挂断会被记成拒接。
            await self.hangUpOnServer(callID)
            if hadTransport { await self.endTransport(callID, .normal) }
        }
    }

    private func rejectIncoming(_ s: CallState) {
        let callID = s.session.id
        if s.inviteReceived {
            Task { await self.endTransport(callID, .declined) }
        } else {
            rejectOnServer(callID)
        }
    }

    // MARK: - 事件

    private func handleGatewayEvent(_ event: GatewayEvent) {
        guard case .call(let record) = event else { return }
        let callID = record.id.lowercased()

        if record.direction == .incoming, record.result == nil, record.answerTimestamp == nil {
            // 事件流不补发旧事件，到了就是现在的，不判过期（网关时钟慢也不能把来电丢掉）。
            let admission = admitIncoming(IncomingRequest(
                callID: callID, peer: record.peer, startTimestamp: record.startTimestamp,
                staleAfter: nil, mustReport: false, mayVerifyBusy: true
            ))
            if case .duplicate = admission { return }
            Task { await self.complete(admission) }
            return
        }

        guard let s = state, s.session.id == callID else { return }
        if let result = record.result {
            guard s.session.isLive else { return }
            CallsLog.manager.info("网关报告通话结束 \(shortID(callID), privacy: .public)：\(result.rawValue, privacy: .public)")
            finish(s, endReason(serverResult: result, for: s.session))
        } else {
            if s.session.isLive { s.confirmedAt = now() }
            fillPeerIfUnknown(s, peer: record.peer)
        }
    }

    private func handleTransportEvent(_ event: CallTransportEvent) {
        switch event {
        case .registrationChanged(let newState):
            registrationState = newState

        case .incomingInvite(let callID):
            handleInvite(callID)

        case .remoteRinging(let callID):
            guard let s = liveState(callID), s.session.phase == .dialing else { return }
            s.confirmedAt = now()
            s.session.phase = .remoteRinging
            publish()

        case .connected(let callID):
            guard let s = liveState(callID), s.session.phase != .active else { return }
            if s.session.direction == .incoming, !s.inviteReceived { return }
            s.session.phase = .active
            s.session.connectedAt = now()
            s.confirmedAt = now()
            s.transportHasCall = true
            publish()
            CallsLog.manager.info("接通 \(shortID(s.session.id), privacy: .public)")
            if s.isPresented { systemUI.reportConnected(callID: s.session.id) }

        case .ended(let callID, let cause):
            guard let s = liveState(callID) else { return }
            finish(s, endReason(transportCause: cause, for: s.session))
        }
    }

    private func handleSystemAction(_ action: SystemCallAction) {
        switch action {
        case .answer(let callID):
            guard presentedLiveState?.session.id == callID.lowercased() else { return }
            answer(fromSystem: true)
        case .end(let callID):
            guard presentedLiveState?.session.id == callID.lowercased() else { return }
            hangUp()
        case .answerTimedOut(let callID):
            guard let s = presentedLiveState, s.session.id == callID.lowercased(),
                  s.session.direction == .incoming else { return }
            answerTimedOut(s)
        case .setMuted(let callID, let muted):
            guard presentedLiveState?.session.id == callID.lowercased() else { return }
            setMuted(muted, fromSystem: true)
        case .playDTMF(let callID, let digits):
            guard presentedLiveState?.session.id == callID.lowercased() else { return }
            sendDTMF(digits)
        case .audioSessionActivated:
            audioSessionDidChange(isActive: true)
        case .audioSessionDeactivated:
            audioSessionDidChange(isActive: false)
        }
    }

    /// 音频会话激活或失效：转给音频路由和 transport（transport 据此启停音频引擎）。
    ///
    /// CallKit 模式下由 `SystemCallUI` 的 `.audioSessionActivated` / `.audioSessionDeactivated` 触发，不用直接调。
    /// app 内来电界面模式（`InAppCallUI`，模拟器）没有系统替你激活：app 自己激活音频会话之后调这里，
    /// 否则 transport 的音频引擎不会启动。
    public func audioSessionDidChange(isActive: Bool) {
        audioRoute.audioSessionDidChange(isActive: isActive)
        transport.audioSessionDidChange(isActive: isActive)
    }

    // MARK: - 结束与清理

    private func finish(_ s: CallState, _ reason: CallEndReason) {
        guard isLive(s) else { return }
        let callID = s.session.id
        s.session.phase = .ended(reason)
        s.session.endedAt = now()
        s.inviteWaitTask?.cancel()
        remember(callID)
        if s.session.isSpeakerOn { try? audioRoute.setSpeakerEnabled(false) }
        CallsLog.manager.info("通话结束 \(shortID(callID), privacy: .public)：\(String(describing: reason), privacy: .public)")
        publish()

        // 还没向系统报告完的来电，由 `present` 收尾。
        guard s.isPresented else { return }
        systemUI.reportEnded(callID: callID, reason: reason)
        onCallEnded?(s.session)
        let linger = configuration.endedSessionLinger
        let clock = self.clock
        s.lingerTask = Task { [weak self] in
            try? await clock.sleep(for: linger)
            guard !Task.isCancelled, let self, self.state === s else { return }
            self.state = nil
            self.publish()
        }
    }

    /// 换上新的一通。旧的只可能是已结束、正在显示的那通。
    private func install(_ s: CallState) {
        state?.lingerTask?.cancel()
        s.confirmedAt = now()
        state = s
        publish()
    }

    private func discard(_ s: CallState) {
        guard state === s else { return }
        state = nil
        publish()
    }

    private func publish() {
        let visible = state.flatMap { $0.isPresented ? $0.session : nil }
        if visible != current { current = visible }
        let live = state?.session.isLive ?? false
        if live != hasLiveCall { hasLiveCall = live }
    }

    private func remember(_ callID: String) {
        guard !handledCallIDs.contains(callID) else { return }
        handledCallIDs.append(callID)
        if handledCallIDs.count > 64 { handledCallIDs.removeFirst(handledCallIDs.count - 64) }
    }

    private func fillPeerIfUnknown(_ s: CallState, peer: PeerID) {
        // 空号码也算还不知道：网关可能先报来电、后拿到号码（模块的 RING 先于 +CLIP），推送里的 `from` 就是空的，
        // 之后的通话事件才带号码。真的隐藏号码时之后来的也是空的，保持原样。
        switch s.session.peer {
        case nil: break
        case ""? where !peer.isEmpty: break
        default: return
        }
        s.session.peer = peer
        publish()
        if s.isPresented, s.session.isLive { systemUI.reportPeerUpdated(callID: s.session.id, peer: peer) }
    }

    private func rejectOnServer(_ callID: String) {
        Task {
            do {
                try await self.client.rejectCall(id: callID)
            } catch {
                // 失败也无妨：迟到的 INVITE 会在 SIP 层被拒掉。
                CallsLog.manager.error("拒接请求失败 \(shortID(callID), privacy: .public)：\(readableDescription(of: error), privacy: .public)")
            }
        }
    }

    /// 尽力让网关结束这通（`POST /v1/calls/{id}/hangup`，幂等）。失败只记日志。
    private func hangUpOnServer(_ callID: String) async {
        do {
            try await client.hangUpCall(id: callID)
        } catch {
            CallsLog.manager.error("网关挂断失败 \(shortID(callID), privacy: .public)：\(readableDescription(of: error), privacy: .public)")
        }
    }

    private func endTransport(_ callID: String, _ reason: TransportHangupReason) async {
        do {
            try await transport.end(callID: callID, reason: reason)
        } catch {
            CallsLog.manager.error("结束 SIP 通话失败 \(shortID(callID), privacy: .public)")
        }
    }

    /// 有限次重试。返回 nil 表示期间这通电话已经结束，调用方直接退出。
    private func attempt<T: Sendable>(
        _ s: CallState,
        retryIf shouldRetry: (any Error) -> Bool,
        _ operation: () async throws -> T
    ) async -> Result<T, any Error>? {
        var attemptNumber = 1
        while true {
            do {
                let value = try await operation()
                return isLive(s) ? .success(value) : nil
            } catch {
                guard isLive(s) else { return nil }
                guard attemptNumber < configuration.setupAttempts, shouldRetry(error) else { return .failure(error) }
                CallsLog.manager.info("第 \(attemptNumber) 次尝试失败，稍后重试：\(readableDescription(of: error), privacy: .public)")
            }
            do { try await clock.sleep(for: configuration.setupRetryDelay) } catch { return nil }
            guard isLive(s) else { return nil }
            attemptNumber += 1
        }
    }

    // MARK: - 状态查询

    private func isLive(_ s: CallState) -> Bool {
        state === s && s.session.isLive
    }

    private func liveState(_ rawID: String) -> CallState? {
        guard let s = state, s.session.id == rawID.lowercased(), s.session.isLive else { return nil }
        return s
    }

    private var presentedLiveState: CallState? {
        guard let s = state, s.isPresented, s.session.isLive else { return nil }
        return s
    }

    // MARK: - 结束原因翻译

    private func endReason(serverResult result: CallRecord.Result?, for session: CallSession) -> CallEndReason {
        if session.connectedAt != nil {
            return result == .failed ? .failed(localized("通话中断")) : .remoteHangUp
        }
        switch session.direction {
        case .incoming:
            switch result {
            case .answered?, .rejected?: return .answeredElsewhere
            case .failed?: return .failed(localized("网关报告来电失败"))
            case .missed?, .cancelled?, .busy?, nil: return .missed
            }
        case .outgoing:
            switch result {
            case .busy?: return .remoteBusy
            case .cancelled?: return .cancelled
            case .failed?: return .failed(localized("网关报告呼叫失败"))
            case .answered?: return .remoteHangUp
            case .missed?, .rejected?, nil: return .noAnswer
            }
        }
    }

    private func endReason(transportCause cause: TransportEndCause, for session: CallSession) -> CallEndReason {
        if session.connectedAt != nil {
            switch cause {
            case .localRequest: return .localHangUp
            case .failed(let detail): return .failed(detail)
            default: return .remoteHangUp
            }
        }
        switch session.direction {
        case .incoming:
            switch cause {
            case .completedElsewhere: return .answeredElsewhere
            case .failed(let detail): return .failed(detail)
            case .localRequest: return .declined
            case .remoteHangUp, .busy, .declined, .noAnswer: return .missed
            }
        case .outgoing:
            switch cause {
            case .busy: return .remoteBusy
            case .failed(let detail): return .failed(detail)
            case .localRequest: return .cancelled
            case .declined, .noAnswer, .remoteHangUp, .completedElsewhere: return .noAnswer
            }
        }
    }
}

/// 一通电话的内部状态。`current` 是它的快照。
@MainActor
private final class CallState {
    var session: CallSession
    /// 已被 `SystemCallUI` 接受，界面可见。
    var isPresented = false
    var inviteReceived = false
    /// INVITE 先于来电通知到达：不需要 register / callReady，只需补查号码。
    var inviteArrivedFirst = false
    /// 用户已点接听（可能在 INVITE 之前）。
    var answerRequested = false
    var answerSent = false
    /// 已经请 transport 为这通来电做准备（`prepareIncoming`，通话通道的 attach）。
    var incomingPrepared = false
    /// SIP 栈里有这通电话（去电已发出，或来电已接听），静音等操作才需要下发。
    var transportHasCall = false
    /// 去电已经调了 `transport.startCall`（可能还没返回）：这时取消也要经 transport，免得它连上后照样拨出。
    var startCallRequested = false
    /// 最近一次有迹象表明这通还活着的时间（建立、SIP 进展、服务端核对）。
    var confirmedAt = Date.distantPast
    var setupTask: Task<Void, Never>?
    var inviteWaitTask: Task<Void, Never>?
    var lingerTask: Task<Void, Never>?
    var dtmfTail: Task<Void, Never>?

    init(session: CallSession) {
        self.session = session
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
