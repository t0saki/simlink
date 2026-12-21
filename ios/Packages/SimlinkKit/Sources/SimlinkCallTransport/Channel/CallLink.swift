import Foundation
import os
import SimlinkCalls
import SimlinkCore
import SimlinkMedia

/// 通话通道的计时参数（docs/transport.md 6.2、6.4）。默认值就是文档里的数，测试里可以缩短。
public struct CallChannelTiming: Sendable, Equatable {
    /// 一次连接从建 socket 到发出 `attach` / `dial`（含 Noise 握手）最多等多久。
    public var connectTimeout: Duration
    /// 通道断了（或一开始就连不上）之后，最多花多久重连、接回。和 home 保留通话的 10 秒对应（6.4）。
    public var reconnectGrace: Duration
    /// 来电还在振铃、本机没点接听时通道断了：home 那边照常振铃，不受 10 秒保留期限制（6.4，api.md 6.2），
    /// 所以这里也不按 `reconnectGrace` 放弃，按封顶的退避一直重连，最多这么久。取得远长于运营商的振铃时长，
    /// 只是给"一直连不上"设个上限，免得通道永远不收尾。
    public var ringingHold: Duration
    /// 没有音频在流时多久发一次 `ping`（6.2）。
    public var pingInterval: Duration
    /// 多久收不到 home 的任何消息就判死（6.2）。
    public var livenessTimeout: Duration
    /// 通话中多久收不到音频帧就判定路径已死（6.4），不等 TCP 自己发现。
    public var audioGapTimeout: Duration
    /// 通话中（接通时、每次接回后）这条连接上多久一帧音频都没收到，就按断流处理、重连。
    /// `audioGapTimeout` 从第一帧算起，一帧都没有时靠这个。下行帧来自模块（home 只转发模块读出来的 PCM，
    /// 不补帧），模块是不是一直出帧只在一通去电上测过（modem-notes.md），所以这里取得宽松些，次数也有限。
    public var firstAudioTimeout: Duration
    /// 每通电话最多因为"等不到第一帧"重连几次。用完后不再等第一帧，连接照常挂着（通话不因没声音结束）；
    /// 收到任何一帧音频后次数清零、规则重新生效。
    public var silentReconnectLimit: Int
    /// 重连前的等待，第 n 次用第 n 个（超出用最后一个）。第一次立即重连。
    public var reconnectBackoff: [Duration]
    /// 发出 `hangup` 之后最多等 home 关闭通道多久，再自己关。
    public var hangupLinger: Duration

    public init(
        connectTimeout: Duration = .seconds(5),
        reconnectGrace: Duration = .seconds(10),
        ringingHold: Duration = .seconds(120),
        pingInterval: Duration = .seconds(5),
        livenessTimeout: Duration = .seconds(15),
        audioGapTimeout: Duration = .milliseconds(600),
        firstAudioTimeout: Duration = .seconds(3),
        silentReconnectLimit: Int = 2,
        reconnectBackoff: [Duration] = [.zero, .milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2)],
        hangupLinger: Duration = .seconds(1)
    ) {
        self.connectTimeout = connectTimeout
        self.reconnectGrace = reconnectGrace
        self.ringingHold = ringingHold
        self.pingInterval = pingInterval
        self.livenessTimeout = livenessTimeout
        self.audioGapTimeout = audioGapTimeout
        self.firstAudioTimeout = firstAudioTimeout
        self.silentReconnectLimit = max(0, silentReconnectLimit)
        self.reconnectBackoff = reconnectBackoff.isEmpty ? [.zero] : reconnectBackoff
        self.hangupLinger = hangupLinger
    }
}

/// `CallLink` 报给 `GatewayCallTransport`（主 actor）的事。只有控制面的事件，音频帧不经过这里。
enum CallLinkEvent: Sendable {
    case transport(CallTransportEvent)
    /// 通道和 home 之间通了（收到了 `state`），或者在宽限期内一直没通、放弃了。
    case reachability(Bool)
    /// 这条 link 收尾完毕，可以丢掉了。
    case finished(callID: String, link: ObjectIdentifier)
    /// 连接在发出 `attach` / `dial` 之前就断了（每通电话只报一次）：明文模式下可能是升级请求被 401 拒了
    /// （Network.framework 分不出 401 和连不上），密封模式下可能是网关不认这把设备密钥、握手后直接关了通道
    /// （transport.md 4.2）。transport 用 HTTP 接口问一次凭据还有没有效。
    case upgradeFailed(callID: String, link: ObjectIdentifier)
}

/// 一通电话的通话通道（docs/transport.md 第 6 节）：信令、探活、断线接回和音频收发。
///
/// 一通电话一个 `CallLink`，一个 `VoiceEngine`；断线接回时换新的 socket（每条连接一条 WebSocket），
/// 引擎和抖动缓冲不换。
///
/// 线程：所有状态只在自己的串行队列 `queue` 上读写；socket 回调、定时器、上行麦克风帧也都在这条队列上处理，
/// 每一帧的加解密、入队、发送都不经过主 actor。控制面的结果经 `emit` 交给主 actor 上的 transport。
/// 引擎的启停在另一条串行队列 `engineQueue` 上（真机上建音频单元要几十毫秒，不能卡住收包）。
///
/// `@unchecked Sendable` 的依据：可变状态只在 `queue`（引擎相关的在 `engineQueue`）上访问；
/// 对外的方法都是先 `async` 到对应队列再动状态。
final class CallLink: @unchecked Sendable {
    enum Role: Sendable, Equatable {
        case incoming
        case outgoing(number: String)
    }

    /// 当前这条连接走到哪一步了。
    private enum Phase: Equatable {
        /// 没有连接：还没开始，或者在等下一次重连。
        case idle
        /// socket 建了，等 WebSocket 握手。
        case connecting
        /// 密封模式：Noise 握手消息 1 已发，等消息 2。
        case handshaking
        /// `attach` / `dial` 已发，这条连接上还没收到 `state`。
        case awaitingReply
        /// 这条连接上收到过 `state`：通话通道对上了。
        case attached
        /// 本机发了 `hangup`，等 home 关闭通道。
        case closing
        case finished
    }

    typealias Completion = @Sendable (Result<Void, any Error>) -> Void

    let callID: String
    let role: Role
    let queue: DispatchQueue

    private let credentials: Credentials
    private let socketFactory: any CallSocketFactory
    private let scheduler: any CallScheduler
    private let timing: CallChannelTiming
    private let engine: any VoiceEngine
    private let emit: @Sendable (CallLinkEvent) -> Void
    private let engineQueue: DispatchQueue

    // MARK: 以下只在 `queue` 上访问

    private var phase = Phase.idle
    /// 连接的代号：每换一条连接加一，旧连接的回调和定时器按代号丢弃。
    private var generation = 0
    private var socket: (any CallSocket)?
    private var handshake: NoiseChannelHandshake?
    private var session: NoiseChannelSession?

    /// home 最近一次报的通话状态。
    private var homeState: CallChannelState?
    /// 在任何一条连接上收到过 `state`：之后重连都发 `attach`（去电也不再重发 `dial`）。
    private var everAttached = false
    private var inviteEmitted = false
    private var remoteRingingEmitted = false
    private var connectedEmitted = false
    /// home 说这通已经结束了（`state ended` 或 `error`）。
    private var endedByHome = false
    /// 本机挂断了：之后不再向上报结束。
    private var endedLocally = false

    private var answerRequested = false
    /// `answer` 发在了哪条连接上。断线接回后 home 仍报 `ringing` 就再发一次。
    private var answerGeneration: Int?
    private var pendingAnswers: [Completion] = []
    /// 去电：`dial` 发出之后完成。
    private var pendingStart: Completion?

    /// 开始失联的时刻：一开始连接、或连接断了。收到 `state` 时清空。
    private var lostSince: UInt64?
    private var reconnectAttempt = 0
    /// 这次失联已经向 transport 报过"连不上"（振铃中过了宽限期还在重连时）。接回后清掉。
    private var unreachableReported = false
    /// 已经报过 `upgradeFailed`：每通电话只请 transport 查一次凭据。
    private var upgradeFailureReported = false

    /// 上行音频 seq：每条连接从 0 起（6.3）。
    private var uplinkSeq: UInt32 = 0
    /// 下行 seq 映射到引擎的偏移：每条新连接 home 从 0 重新计，引擎看到的往上走，换连接时跳一段让抖动估计重取基线。
    private var downlinkBase: UInt32 = 0
    private var lastEngineSeq: UInt32?
    private var pingCounter: UInt64 = 0
    private var lastReceived: UInt64 = 0
    private var lastAudioReceived: UInt64?
    private var lastAudioSent: UInt64?
    /// 通话中、这条连接上已经收到过音频：从这时起 600 ms 没有音频帧就判死。
    private var audioWatchArmed = false
    /// 这条连接上 home 报了 `active`、还没收到第一帧音频：从这时起等 `firstAudioTimeout`。
    private var awaitingFirstAudioSince: UInt64?
    /// 因为等不到第一帧已经重连了几次。收到音频清零。
    private var silentReconnects = 0
    /// 重连次数用完、最后一次也没等到第一帧：之后不再等第一帧（和只有 600 ms 规则时一样挂着）。收到音频后恢复。
    private var firstAudioWatchOff = false

    private var connectTimer: (any CallTimerToken)?
    private var reconnectTimer: (any CallTimerToken)?
    private var graceTimer: (any CallTimerToken)?
    private var pingTimer: (any CallTimerToken)?
    private var watchdogTimer: (any CallTimerToken)?
    private var lingerTimer: (any CallTimerToken)?

    // MARK: 以下只在 `engineQueue` 上访问

    private var engineDiscarded = false
    /// 这通电话到目前为止的音频统计。引擎的 `stop()` 会把它自己的统计清零（音频会话中途失效再激活时也会停一次），
    /// 所以每次停之前把那一段的统计加进来，通话结束时记一行日志。
    private var callAudioStats = VoiceEngineStats()

    init(
        callID: String,
        role: Role,
        credentials: Credentials,
        socketFactory: any CallSocketFactory,
        scheduler: any CallScheduler,
        timing: CallChannelTiming,
        engine: any VoiceEngine,
        emit: @escaping @Sendable (CallLinkEvent) -> Void
    ) {
        self.callID = callID
        self.role = role
        self.credentials = credentials
        self.socketFactory = socketFactory
        self.scheduler = scheduler
        self.timing = timing
        self.engine = engine
        self.emit = emit
        let label = "SimlinkCallTransport.link.\(callID.prefix(8))"
        queue = DispatchQueue(label: label, qos: .userInteractive)
        queue.setSpecific(key: Self.queueKey, value: ObjectIdentifier(queue))
        engineQueue = DispatchQueue(label: label + ".engine", qos: .userInitiated)
        engine.onMicFrame = { [weak self] frame in
            // 引擎的泵队列 → 通道队列：seal 和发送必须和控制消息在同一条队列上排队（同一个 Noise 计数器）。
            guard let self else { return }
            self.queue.async { self.sendMicFrame(frame) }
        }
    }

    deinit {
        // transport 释放时还没收尾：这时已经没有别的引用，直接关。
        socket?.close(code: 1001)
        engine.onMicFrame = nil
        engine.recordingSink = nil
        engine.stop()
    }

    // MARK: - 对外（任意线程调用）

    /// 开始连接。去电时 `onStart` 在 `dial` 发出后（或者确定发不出去时）调用一次。
    func start(onStart: Completion? = nil) {
        queue.async { [self] in
            pendingStart = onStart
            lostSince = scheduler.now()
            scheduleGraceTimer()
            connect()
        }
    }

    /// 接听。`answer` 发出后完成；通道还没对上（或正在接回）时先记下，对上、home 报 `ringing` 后立刻发。
    func answer(_ completion: @escaping Completion) {
        queue.async { [self] in
            if phase == .finished || endedByHome || endedLocally {
                completion(.failure(endedByHome ? Self.callGone : Self.channelDown))
                return
            }
            if homeState == .active {
                completion(.success(()))
                return
            }
            let wasHoldingRinging = holdsRinging
            answerRequested = true
            pendingAnswers.append(completion)
            if phase == .attached, homeState == .ringing {
                sendAnswer()
            } else if wasHoldingRinging, lostSince != nil {
                // 振铃中断线、一直在重连时点了接听：从现在起按通话的宽限期算，接不回就让接听失败
                // （CallManager 按失败结束并补调 hangup，api.md 6.1 要点 3）。
                lostSince = scheduler.now()
                scheduleGraceTimer()
            }
        }
    }

    /// 本机挂断。`completion(true)` 表示 home 已经知道了（`hangup` 已发出，或者 home 早就结束了这通）；
    /// `false` 表示通道不通、没能告诉 home，调用方可以走 HTTP 兜底。
    func hangUp(_ reason: TransportHangupReason, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            // home 已经结束了这通，或者之前已经挂断过（重复调用）：没有要告诉 home 的了。
            if endedByHome || endedLocally {
                completion(true)
                return
            }
            // 宽限期内没接回、已经放弃：home 那边可能还留着这通，交给调用方兜底。
            guard phase != .finished else {
                completion(false)
                return
            }
            endedLocally = true
            answerRequested = false
            failPending(CancellationError())
            stopEngine()
            guard phase == .attached || phase == .awaitingReply else {
                completion(false)
                finish(closeCode: 1000)
                return
            }
            log.info("挂断 \(self.shortID, privacy: .public)：\(Self.wireReason(reason), privacy: .public)")
            sendControl(CallControl.Hangup(reason: Self.wireReason(reason))) { error in completion(error == nil) }
            phase = .closing
            cancelConnectionTimers()
            cancel(&graceTimer)
            cancel(&reconnectTimer)
            let generation = self.generation
            lingerTimer = scheduler.schedule(after: timing.hangupLinger, on: queue) { [weak self] in
                guard let self, self.generation == generation, self.phase == .closing else { return }
                self.finish(closeCode: 1000)
            }
        }
    }

    func sendDTMF(_ digits: String, completion: @escaping @Sendable ((any Error)?) -> Void) {
        queue.async { [self] in
            guard phase == .attached, !endedByHome, !endedLocally else {
                completion(Self.channelDown)
                return
            }
            sendControl(CallControl.DTMF(digits: digits)) { error in completion(error) }
        }
    }

    func setMuted(_ muted: Bool) {
        // 引擎的静音是原子量，任意线程可设；静音时引擎照常每 20 ms 出一帧 0xFF（6.3）。
        engine.isMuted = muted
    }

    func setRecordingSink(_ sink: (any RecordingSink)?) {
        engineQueue.async { [self] in
            guard !engineDiscarded else { return }
            engine.recordingSink = sink
        }
    }

    /// 系统音频会话激活 / 失效：启停音频单元。激活之前到的下行音频留在抖动缓冲里（最近约 200 ms）。
    func setAudioActive(_ active: Bool) {
        engineQueue.async { [self] in
            guard !engineDiscarded else { return }
            if active {
                do {
                    try engine.start()
                } catch {
                    log.error("音频引擎启动失败 \(self.shortID, privacy: .public)：\(String(describing: error), privacy: .public)")
                }
            } else {
                collectEngineStats()
                engine.stop()
            }
        }
    }

    /// transport 核实了凭据已失效（通道连不上，HTTP 接口也回 401）：不再重连，直接按"需要重新配对"结束。
    /// 去电的 `startCall` 抛 `GatewayError.unauthorized`。
    func credentialsRejected() {
        queue.async { [self] in
            guard phase != .finished, !endedByHome, !endedLocally else { return }
            log.error("通话通道 \(self.shortID, privacy: .public)：网关说凭据无效，不再重连")
            failPending(GatewayError.unauthorized)
            emitTransport(.ended(callID: callID, cause: .callChannelUnauthorized()))
            finish(closeCode: 1000)
        }
    }

    /// 测试用：等队列上已经排着的事做完。
    func drain() {
        queue.sync {}
        engineQueue.sync {}
    }

    // MARK: - 连接

    private func connect() {
        guard phase == .idle else { return }
        generation += 1
        let generation = self.generation
        session = nil
        handshake = nil
        if credentials.isSealed {
            do {
                handshake = try NoiseChannelHandshake(credentials: credentials, channel: .call)
            } catch {
                // 凭据里的密钥坏了：重连也没用，只能重新配对。
                log.error("通话通道无法握手：密钥无效")
                giveUp()
                return
            }
        }
        // 密封模式下 home 不看 Authorization（设备身份就是 Noise 静态密钥），也不能把 token 明着交给中转。
        let headers = credentials.isSealed ? [:] : ["Authorization": "Bearer \(credentials.token)"]
        let socket = socketFactory.makeSocket(url: credentials.callChannelURL, headers: headers, queue: queue)
        self.socket = socket
        phase = .connecting
        connectTimer = scheduler.schedule(after: timing.connectTimeout, on: queue) { [weak self] in
            guard let self, self.generation == generation,
                  self.phase == .connecting || self.phase == .handshaking else { return }
            self.connectionLost("连接超时")
        }
        socket.start { [weak self] event in
            // NWConnection 的回调已经在 queue 上；这里只是确认一下，防止实现搞错。
            guard let self else { return }
            dispatchPrecondition(condition: .onQueue(self.queue))
            self.handle(event, generation: generation)
        }
    }

    private func handle(_ event: CallSocketEvent, generation: Int) {
        guard generation == self.generation, phase != .finished, phase != .idle else { return }
        switch event {
        case .ready:
            guard phase == .connecting else { return }
            // 探活从这条连接通了算起。明文模式没有握手应答，不在这里记的话，看门狗拿的是上一条连接
            // （或进程启动时的 0）的"最后收到"时刻，一连上就判死（真实时钟下每条明文连接都活不过发出 dial）。
            lastReceived = scheduler.now()
            if let handshake {
                phase = .handshaking
                socket?.send(handshake.message1, completion: nil)
            } else {
                sendHello()
            }
        case .message(let data):
            received(data)
        case .closed(let code, let reason):
            if phase == .closing {
                finish(closeCode: 1000)
            } else {
                if phase == .connecting || phase == .handshaking, !upgradeFailureReported {
                    // 还没发出 attach / dial 就断了：可能是凭据失效（明文 401、密封模式下设备已撤销）。照常重连，同时请 transport 核实。
                    upgradeFailureReported = true
                    emit(.upgradeFailed(callID: callID, link: ObjectIdentifier(self)))
                }
                connectionLost("通道关闭（\(code.map(String.init) ?? "-")，\(reason)）")
            }
        case .viabilityChanged(let viable):
            if !viable { connectionLost("当前路径不可用") }
        case .betterPathAvailable:
            // 不换线：当前路径还能用。先拆后建一定断音，新路径不通（要认证的 Wi-Fi、到中转不通）时还会把好好的
            // 通话掉线；先建后拆也不安全——home 收到同一设备的新 attach 就把通话交给新连接、关掉旧的
            // （gateway/internal/calls/call.go `attach`），新路径只要能握手就会接手，好坏都退不回来。
            // 当前路径真的不能用时 viability、探活和通话中 600 ms 断流规则会发现，再断开重连（6.4）。
            log.info("有更好的路径，当前连接照常使用 \(self.shortID, privacy: .public)")
        }
    }

    private func received(_ data: Data) {
        lastReceived = scheduler.now()
        if phase == .handshaking {
            guard let handshake else { return }
            do {
                session = try handshake.finish(message2: data)
            } catch {
                connectionLost("握手应答验证失败")
                return
            }
            self.handshake = nil
            sendHello()
            return
        }
        let message: CallChannelMessage
        do {
            if let session {
                message = try session.openCallMessage(data)
            } else {
                message = try CallChannelMessage(decoding: data)
            }
        } catch {
            // 顺序乱了或被篡改：这条连接不能再用（NoiseChannelSession 的约定）。
            connectionLost("消息解不开")
            return
        }
        switch message {
        case .control(let json):
            handleControl(json)
        case .audio(let seq, let payload):
            handleAudio(seq: seq, payload: payload)
        }
    }

    /// 这条连接可以说话了：认领或发起这通电话。
    private func sendHello() {
        cancel(&connectTimer)
        uplinkSeq = 0
        downlinkBase = JitterBuffer.downlinkBase(continuingAfter: lastEngineSeq)
        lastAudioReceived = nil
        lastAudioSent = nil
        audioWatchArmed = false
        awaitingFirstAudioSince = nil
        phase = .awaitingReply
        let hello: any Encodable
        switch role {
        case .outgoing(let number) where !everAttached:
            // 还没收到过 state 时重连也重发 dial：home 对重复的 call_id 当作 attach（6.2）。
            hello = CallControl.Dial(callID: callID, to: number)
        default:
            hello = CallControl.Attach(callID: callID)
        }
        sendControl(hello) { [weak self] error in
            guard let self, error == nil, let start = self.pendingStart else { return }
            self.pendingStart = nil
            start(.success(()))
        }
        schedulePing()
        armWatchdog()
    }

    // MARK: - 控制消息

    private func handleControl(_ json: Data) {
        guard let message = CallControl.Incoming.decode(json) else {
            log.error("不认识的控制消息 \(self.shortID, privacy: .public)")
            return
        }
        switch message.t {
        case "state": handleState(message)
        case "error": handleError(code: message.code ?? "")
        case "pong": break
        default: log.info("忽略控制消息 \(message.t, privacy: .public)")
        }
    }

    private func handleState(_ message: CallControl.Incoming) {
        if let id = message.callID, id.lowercased() != callID {
            log.error("state 的 call_id 不是这通，忽略")
            return
        }
        guard let state = message.state.flatMap(CallChannelState.init(rawValue:)) else {
            log.error("不认识的通话状态 \(message.state ?? "-", privacy: .public)")
            return
        }
        // 本机已经挂断：只等 home 的 ended / 关闭，别的状态不再上报。
        if phase == .closing, state != .ended { return }
        if phase == .awaitingReply {
            phase = .attached
            reconnectAttempt = 0
            lostSince = nil
            unreachableReported = false
            cancel(&graceTimer)
            emit(.reachability(true))
        }
        if let codec = message.codec, codec.lowercased() != "pcmu" {
            log.error("home 选了不支持的编码 \(codec, privacy: .public)")
        }
        everAttached = true
        homeState = state
        if let start = pendingStart {
            pendingStart = nil
            start(.success(()))
        }
        switch state {
        case .ringing:
            if role == .incoming, !inviteEmitted {
                inviteEmitted = true
                log.info("来电已对上 \(self.shortID, privacy: .public)")
                emitTransport(.incomingInvite(callID: callID))
            }
            if answerRequested, answerGeneration != generation, phase == .attached { sendAnswer() }
        case .dialing:
            break
        case .alerting:
            if !remoteRingingEmitted {
                remoteRingingEmitted = true
                emitTransport(.remoteRinging(callID: callID))
            }
        case .active:
            resolveAnswers(.success(()))
            if !connectedEmitted {
                connectedEmitted = true
                log.info("接通 \(self.shortID, privacy: .public)")
                emitTransport(.connected(callID: callID))
            }
            if !audioWatchArmed, !firstAudioWatchOff, awaitingFirstAudioSince == nil {
                awaitingFirstAudioSince = scheduler.now()
            }
            armWatchdog()
        case .ended:
            log.info("home 报告结束 \(self.shortID, privacy: .public)：\(message.result ?? "-", privacy: .public)")
            homeEnded(cause: .callChannel(result: message.result), pendingError: Self.callGone)
        }
    }

    private func handleError(code: String) {
        log.info("home 拒绝 \(self.shortID, privacy: .public)：\(code, privacy: .public)")
        homeEnded(cause: .callChannel(errorCode: code), pendingError: Self.gatewayError(forCode: code))
    }

    private func sendAnswer() {
        answerGeneration = generation
        log.info("接听 \(self.shortID, privacy: .public)")
        sendControl(CallControl.Answer()) { [weak self] error in
            // 发不出去的话这条连接也断了：接回后 home 还报 ringing 会再发。
            guard let self, error == nil else { return }
            self.resolveAnswers(.success(()))
        }
    }

    // MARK: - 音频

    private func handleAudio(seq: UInt32, payload: Data) {
        guard phase == .attached || phase == .awaitingReply else { return }
        let now = scheduler.now()
        lastAudioReceived = now
        let engineSeq = downlinkBase &+ seq
        lastEngineSeq = engineSeq
        engine.enqueueFarEnd(seq: engineSeq, muLaw: payload)
        if homeState == .active, !audioWatchArmed {
            audioWatchArmed = true
            awaitingFirstAudioSince = nil
            silentReconnects = 0
            firstAudioWatchOff = false
            armWatchdog()
        }
    }

    private func sendMicFrame(_ frame: MicFrame) {
        guard phase == .attached, !endedByHome, !endedLocally else { return }
        // 来电在接通之前不发上行：振铃时麦克风的声音不能出本机（下行也是从 answer 被执行起才有，6.3）。
        if role == .incoming, homeState != .active { return }
        let message = CallChannelMessage.audio(seq: uplinkSeq, payload: Data(frame.muLaw))
        uplinkSeq &+= 1
        lastAudioSent = scheduler.now()
        send(message, completion: nil)
    }

    // MARK: - 发送

    private func sendControl(_ value: some Encodable, completion: (@Sendable ((any Error)?) -> Void)?) {
        let message: CallChannelMessage
        do {
            message = try CallControl.message(value)
        } catch {
            completion?(error)
            return
        }
        send(message, completion: completion)
    }

    /// 编码（密封模式下再加密）并按顺序交给 socket。completion 在 `queue` 上调用。
    private func send(_ message: CallChannelMessage, completion: (@Sendable ((any Error)?) -> Void)?) {
        guard let socket else {
            completion?(Self.channelDown)
            return
        }
        let wire: Data
        do {
            wire = try session.map { try $0.seal(message) } ?? message.encoded()
        } catch {
            completion?(error)
            return
        }
        guard let completion else {
            socket.send(wire, completion: nil)
            return
        }
        let queue = self.queue
        socket.send(wire) { error in
            // 实现约定在 queue 上回调；兜底再保证一次。
            if DispatchQueue.getSpecific(key: Self.queueKey) == ObjectIdentifier(queue) {
                completion(error)
            } else {
                queue.async { completion(error) }
            }
        }
    }

    private static let queueKey = DispatchSpecificKey<ObjectIdentifier>()

    // MARK: - 探活

    private func schedulePing() {
        cancel(&pingTimer)
        let generation = self.generation
        pingTimer = scheduler.schedule(after: timing.pingInterval, on: queue) { [weak self] in
            guard let self, self.generation == generation else { return }
            self.pingDue()
        }
    }

    private func pingDue() {
        guard phase == .attached || phase == .awaitingReply else { return }
        let now = scheduler.now()
        let interval = UInt64(timing.pingInterval.nanosecondsClamped)
        // 两个方向都有音频在流时不用 ping：对方靠音频就知道这边还活着（6.2）。
        let flowing = [lastAudioReceived, lastAudioSent].allSatisfy { $0.map { now &- $0 < interval } ?? false }
        if !flowing {
            pingCounter += 1
            sendControl(CallControl.Ping(n: pingCounter), completion: nil)
        }
        schedulePing()
    }

    /// 看门狗：下一个可能判死的时刻醒一次。收到消息不用重排定时器，醒来时按最新的时间戳再算。
    private func armWatchdog() {
        cancel(&watchdogTimer)
        let now = scheduler.now()
        var deadline = lastReceived &+ UInt64(timing.livenessTimeout.nanosecondsClamped)
        if let audioDeadline = audioDeadline { deadline = min(deadline, audioDeadline) }
        let delay = deadline > now ? deadline - now : 0
        let generation = self.generation
        watchdogTimer = scheduler.schedule(after: .nanoseconds(Int64(clamping: delay)), on: queue) { [weak self] in
            guard let self, self.generation == generation else { return }
            self.watchdogDue()
        }
    }

    private var audioDeadline: UInt64? {
        guard homeState == .active else { return nil }
        if audioWatchArmed, let last = lastAudioReceived {
            return last &+ UInt64(timing.audioGapTimeout.nanosecondsClamped)
        }
        if let since = awaitingFirstAudioSince {
            return since &+ UInt64(timing.firstAudioTimeout.nanosecondsClamped)
        }
        return nil
    }

    private func watchdogDue() {
        guard phase == .attached || phase == .awaitingReply else { return }
        let now = scheduler.now()
        if now &- lastReceived >= UInt64(timing.livenessTimeout.nanosecondsClamped) {
            connectionLost("\(timing.livenessTimeout) 没有收到任何消息")
            return
        }
        if let audioDeadline, now >= audioDeadline {
            if audioWatchArmed {
                connectionLost("通话中 \(timing.audioGapTimeout) 没有音频")
                return
            }
            // 通道通着（探活照常），但接通 / 接回之后一帧音频都没有：可能是这条路径坏了，重连几次。
            // 也可能是模块这时就是不出下行 PCM（来电、通话中暂停都没在真模块上测过）：那样重连没用，
            // 但通话本身可能还好（对方仍听得到本机），所以次数用完就不再等第一帧，照常挂着，绝不因没声音结束通话。
            awaitingFirstAudioSince = nil
            if silentReconnects < timing.silentReconnectLimit {
                silentReconnects += 1
                connectionLost("通话中 \(timing.firstAudioTimeout) 没有收到第一帧音频（第 \(silentReconnects) 次）")
                return
            }
            firstAudioWatchOff = true
            log.error("通话通道 \(self.shortID, privacy: .public)：重连 \(self.silentReconnects, privacy: .public) 次后仍没有下行音频，不再为此重连，保持连接")
        }
        armWatchdog()
    }

    // MARK: - 断线与接回

    /// 来电还在振铃、本机没点接听，也没挂断：通道断了不影响 home 那边振铃（6.4，api.md 6.2），
    /// 本机这通也不能因为通道一时不通就结束，一直重连到 home 报结束、本机挂断 / 拒接，或者过了 `ringingHold`。
    private var holdsRinging: Bool {
        role == .incoming && homeState == .ringing && !answerRequested && !endedLocally && !endedByHome
    }

    /// 这次失联最多重连多久：振铃中按 `ringingHold`，其余按 `reconnectGrace`。
    private var reconnectLimit: Duration {
        holdsRinging ? timing.ringingHold : timing.reconnectGrace
    }

    /// 这条连接不能用了：在宽限期内退避重连，过了宽限期就放弃（振铃中见 `holdsRinging`）。
    private func connectionLost(_ reason: String, immediately: Bool = false) {
        guard phase != .finished else { return }
        if phase == .closing {
            finish(closeCode: 1000)
            return
        }
        log.info("通话通道断开 \(self.shortID, privacy: .public)：\(reason, privacy: .public)")
        tearDownConnection(closeCode: 1001)
        let now = scheduler.now()
        if lostSince == nil {
            lostSince = now
            scheduleGraceTimer()
        }
        let limitNanos = UInt64(reconnectLimit.nanosecondsClamped)
        let elapsed = now &- (lostSince ?? now)
        guard elapsed < limitNanos else {
            giveUp()
            return
        }
        let backoff = immediately
            ? .zero
            : timing.reconnectBackoff[min(reconnectAttempt, timing.reconnectBackoff.count - 1)]
        reconnectAttempt += 1
        let delay = min(backoff, .nanoseconds(Int64(clamping: limitNanos - elapsed)))
        let generation = self.generation
        reconnectTimer = scheduler.schedule(after: delay, on: queue) { [weak self] in
            guard let self, self.generation == generation, self.phase == .idle else { return }
            self.connect()
        }
    }

    private func scheduleGraceTimer() {
        cancel(&graceTimer)
        guard let lostSince else { return }
        armLossTimer(deadline: lostSince &+ UInt64(timing.reconnectGrace.nanosecondsClamped), lostSince: lostSince)
    }

    private func armLossTimer(deadline: UInt64, lostSince: UInt64) {
        cancel(&graceTimer)
        let now = scheduler.now()
        let delay = deadline > now ? deadline - now : 0
        graceTimer = scheduler.schedule(after: .nanoseconds(Int64(clamping: delay)), on: queue) { [weak self] in
            guard let self, self.lostSince == lostSince, self.phase != .attached,
                  self.phase != .closing, self.phase != .finished else { return }
            self.lossDeadlinePassed(lostSince: lostSince)
        }
    }

    /// 宽限期到了还没接回。振铃中不放弃（`holdsRinging`）：只把"连不上"报给注册状态，接着重连到 `ringingHold`。
    private func lossDeadlinePassed(lostSince: UInt64) {
        let holdDeadline = lostSince &+ UInt64(timing.ringingHold.nanosecondsClamped)
        guard holdsRinging, scheduler.now() < holdDeadline else {
            giveUp()
            return
        }
        if !unreachableReported {
            unreachableReported = true
            log.error("通话通道 \(self.timing.reconnectGrace) 内没能接回，来电仍在振铃，继续重连 \(self.shortID, privacy: .public)")
            emit(.reachability(false))
        }
        armLossTimer(deadline: holdDeadline, lostSince: lostSince)
    }

    private func giveUp() {
        guard phase != .finished else { return }
        log.error("通话通道没能接回，放弃 \(self.shortID, privacy: .public)")
        if !unreachableReported { emit(.reachability(false)) }
        failPending(Self.channelDown)
        if !endedLocally { emitTransport(.ended(callID: callID, cause: .callChannelLost())) }
        finish(closeCode: 1001)
    }

    private func homeEnded(cause: TransportEndCause, pendingError: any Error) {
        guard !endedByHome else { return }
        endedByHome = true
        failPending(pendingError)
        if !endedLocally { emitTransport(.ended(callID: callID, cause: cause)) }
        finish(closeCode: 1000)
    }

    private func tearDownConnection(closeCode: UInt16) {
        generation += 1
        cancelConnectionTimers()
        socket?.close(code: closeCode)
        socket = nil
        session = nil
        handshake = nil
        phase = .idle
    }

    private func cancelConnectionTimers() {
        cancel(&connectTimer)
        cancel(&pingTimer)
        cancel(&watchdogTimer)
    }

    /// 收尾：关连接、停定时器、拆引擎（一通电话一个引擎），通知 transport 丢掉这条 link。
    private func finish(closeCode: UInt16) {
        guard phase != .finished else { return }
        tearDownConnection(closeCode: closeCode)
        phase = .finished
        cancel(&reconnectTimer)
        cancel(&graceTimer)
        cancel(&lingerTimer)
        failPending(endedByHome ? Self.callGone : Self.channelDown)
        stopEngine()
        emit(.finished(callID: callID, link: ObjectIdentifier(self)))
    }

    private func stopEngine() {
        let engine = self.engine
        engineQueue.async { [self] in
            guard !engineDiscarded else { return }
            engineDiscarded = true
            engine.onMicFrame = nil
            engine.recordingSink = nil
            collectEngineStats()
            engine.stop()
            logCallAudioStats()
        }
    }

    /// 在 `engineQueue` 上、引擎停下之前调用：`stats` 只读原子量和泵的锁，不碰实时线程。
    private func collectEngineStats() {
        callAudioStats = callAudioStats.adding(engine.stats)
    }

    /// 通话结束时的一行音频统计（只有计数，没有号码）。音质有问题时先看这一行。
    private func logCallAudioStats() {
        let s = callAudioStats
        let p = s.playout
        let u = s.uplink
        log.info("""
            通话音频统计 \(self.shortID, privacy: .public)：\
            下行 收 \(p.receivedFrames, privacy: .public) 帧，上游缺 \(p.lostFrames, privacy: .public) 帧，\
            欠载 \(p.underruns, privacy: .public) 次，丢帧 \(p.droppedFrames, privacy: .public)（低能量 \(p.lowEnergyDrops, privacy: .public)），\
            最高目标水位 \(p.targetDelay.wholeMilliseconds, privacy: .public) ms；\
            上行 发 \(u.framesSent, privacy: .public) 帧（静音 \(u.mutedFrames, privacy: .public)，补静音 \(u.fillerFrames, privacy: .public)），\
            丢麦克风样本 \(u.discardedMicSamples, privacy: .public)，重对齐 \(u.resyncs, privacy: .public) 次，\
            输入溢出样本 \(s.micOverflowSamples, privacy: .public)；\
            音频单元重建 \(s.rebuilds, privacy: .public) 次，最多连续失败 \(s.audioUnitFailures, privacy: .public) 次
            """)
    }

    /// 测试用：这通电话累计的音频统计。
    func accumulatedAudioStats() -> VoiceEngineStats {
        engineQueue.sync { callAudioStats }
    }

    // MARK: - 小工具

    private func failPending(_ error: any Error) {
        if let start = pendingStart {
            pendingStart = nil
            start(.failure(error))
        }
        resolveAnswers(.failure(error))
    }

    private func resolveAnswers(_ result: Result<Void, any Error>) {
        let waiting = pendingAnswers
        pendingAnswers.removeAll()
        waiting.forEach { $0(result) }
    }

    private func emitTransport(_ event: CallTransportEvent) {
        emit(.transport(event))
    }

    private func cancel(_ timer: inout (any CallTimerToken)?) {
        timer?.cancel()
        timer = nil
    }

    private var shortID: String { String(callID.prefix(8)) }

    private var log: Logger { CallTransportLog.channel }

    static func wireReason(_ reason: TransportHangupReason) -> String {
        switch reason {
        case .normal: "normal"
        case .declined: "decline"
        case .busy: "busy"
        }
    }

    /// 通道不通时的错误（可重试的传输层错误）。
    static let channelDown = GatewayError.transport("call channel unavailable")
    /// 这通已经结束了（`CallManager` 按未接 / 已结束处理，见 api.md 6.1 要点 3）。
    static let callGone = GatewayError.server(status: 409, code: "call_ended", message: "")

    /// `error` 消息的码换成和 HTTP 接口一样的 `GatewayError`（api.md 1.4），调用方按同一套规则处理。
    static func gatewayError(forCode code: String) -> GatewayError {
        switch code {
        case "busy": .busy
        case "modem_offline": .modemOffline
        case "not_found": .server(status: 404, code: code, message: "")
        case "call_ended": callGone
        case "emergency_blocked": .server(status: 403, code: code, message: "")
        default: .server(status: 400, code: code, message: "")
        }
    }
}

extension VoiceEngineStats {
    /// 把引擎下一段（上次停下之后到这次停下之前）的统计加进来：计数相加；目标水位取最高的，
    /// 连续失败次数取最多的（它们不是累计量）；当前水位用最新的。
    func adding(_ next: VoiceEngineStats) -> VoiceEngineStats {
        var sum = self
        sum.playout.currentDelay = next.playout.currentDelay
        sum.playout.targetDelay = max(playout.targetDelay, next.playout.targetDelay)
        sum.playout.underruns += next.playout.underruns
        sum.playout.droppedFrames += next.playout.droppedFrames
        sum.playout.lowEnergyDrops += next.playout.lowEnergyDrops
        sum.playout.lostFrames += next.playout.lostFrames
        sum.playout.receivedFrames += next.playout.receivedFrames
        sum.uplink.framesSent += next.uplink.framesSent
        sum.uplink.mutedFrames += next.uplink.mutedFrames
        sum.uplink.fillerFrames += next.uplink.fillerFrames
        sum.uplink.discardedMicSamples += next.uplink.discardedMicSamples
        sum.uplink.resyncs += next.uplink.resyncs
        sum.micOverflowSamples += next.micOverflowSamples
        sum.rebuilds += next.rebuilds
        sum.audioUnitFailures = max(audioUnitFailures, next.audioUnitFailures)
        return sum
    }
}

private extension Duration {
    /// 整毫秒（截断），只用于日志。
    var wholeMilliseconds: Int64 { nanosecondsClamped / 1_000_000 }
}
