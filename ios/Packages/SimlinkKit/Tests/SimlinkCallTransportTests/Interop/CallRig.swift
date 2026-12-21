import Foundation
import Synchronization
import Testing
@testable import SimlinkCallTransport
import SimlinkCalls
@testable import SimlinkCore
import SimlinkMedia

/// 联调用的一整套 app 通话栈：真实的 `HTTPGatewayClient`、`GatewayEventStream`、`GatewayCallTransport`
/// （Network.framework 的 `NWCallSocket`，外面包一层能被测试"拔线"的壳）、每通电话一个 `ToneEngine`
/// （真实计时的 `LoopbackVoiceEngine`，麦克风换成固定的 1 kHz 音）、`CallManager`。
@MainActor
final class CallRig {
    let mode: Interop.Mode
    let credentials: Credentials
    let client: HTTPGatewayClient
    let stream: GatewayEventStream
    let recorder: EventRecorder
    let sockets = KillableSocketFactory()
    let engines = EngineBox()
    let transport: GatewayCallTransport
    let ui = RecordingCallUI()
    let manager: CallManager

    init(_ mode: Interop.Mode, credentials: Credentials) {
        self.mode = mode
        self.credentials = credentials
        client = HTTPGatewayClient(credentials: credentials)
        stream = GatewayEventStream(credentials: credentials, configuration: .interop)
        recorder = EventRecorder(stream)
        let engines = self.engines
        transport = GatewayCallTransport(
            credentials: credentials, fallback: client,
            configuration: .init(socketFactory: sockets, makeEngine: {
                let engine = ToneEngine()
                engines.set(engine)
                return engine
            })
        )
        manager = CallManager(
            client: client, events: stream, transport: transport, systemUI: ui, audioRoute: NoopAudioRoute(),
            // 结束的通话多留一会儿，断言结束原因时不会已经被清掉。
            configuration: .init(endedSessionLinger: .seconds(60))
        )
    }

    /// 配好一台设备（带推送 token，推送记录里能看到它），连上事件流。
    static func make(_ mode: Interop.Mode) async throws -> CallRig {
        // 从已知状态开始：模块在线、VoLTE 已注册、没有通话（前一个用例失败时可能留着一通，最多等它的宽限期过去）。
        try await Interop.eventually("模块空闲", timeout: .seconds(15)) {
            let r = try await Interop.admin("POST", "/admin/modem", json: ["online": true, "ims_registered": true])
            return r.status == 200 && r.object["in_call"] as? Bool == false
        }
        let credentials = try await Interop.pair(mode, name: "interop calls \(mode)")
        let rig = CallRig(mode, credentials: credentials)
        try await rig.client.updateDevice(DeviceInfo(
            apnsToken: String(repeating: "0a", count: 32), voipToken: String(repeating: "0b", count: 32),
            pushEnvironment: .sandbox, bundleID: "com.example.simlink"
        ))
        rig.stream.start()
        _ = await rig.recorder.wait("事件流连上") { $0 == .connected }
        return rig
    }

    func close() {
        stream.stop()
    }

    var engine: ToneEngine? { engines.current }
    var phase: CallPhase? { manager.current?.phase }

    /// 等当前通话走到某个阶段（真实时间）。
    func waitPhase(
        _ description: String, timeout: Duration = .seconds(10),
        sourceLocation: SourceLocation = #_sourceLocation,
        _ match: (CallPhase?) -> Bool
    ) async {
        await Interop.eventually(description, timeout: timeout, sourceLocation: sourceLocation) { match(self.phase) }
    }

    /// 网关上这通的通话记录，等它有了最终结果。
    func finalRecord(_ id: String, sourceLocation: SourceLocation = #_sourceLocation) async throws -> CallRecord? {
        var record: CallRecord?
        try await Interop.eventually("通话记录有结果", sourceLocation: sourceLocation) {
            record = try await client.call(id: id)
            return record?.result != nil
        }
        return record
    }

    /// 同步流里这通的最后一条 `call.upsert`。
    func syncedRecord(_ id: String) async throws -> CallRecord? {
        let (events, _) = try await Interop.syncAll(client, from: SyncPage.initialCursor)
        return events.compactMap { e -> CallRecord? in
            if case .callUpsert(let c) = e.event, c.id == id { c } else { nil }
        }.last
    }
}

final class EngineBox: Sendable {
    private let engine = Mutex<ToneEngine?>(nil)
    func set(_ e: ToneEngine) { engine.withLock { $0 = e } }
    var current: ToneEngine? { engine.withLock { $0 } }
}

// MARK: - 引擎

/// 真实计时的回环引擎，只是把麦克风换成固定的正弦音（每帧整数个周期，帧与帧完全相同），
/// 并记下下行收到了什么：模拟模块的回声模式把上行原样延迟 1 秒送回，μ-law → PCM → μ-law 往返不改字节，
/// 所以下行里出现和上行一模一样的帧，就是自己的声音转了一圈回来了（回铃音是 450 Hz，不会混淆）。
///
/// 量回声延迟：先发 1 kHz；`switchTone()` 之后改发 2 kHz，从切换到第一帧 2 kHz 回来的时间就是往返延迟
/// （切换前发出去、还在路上的 1 kHz 不算）。
final class ToneEngine: VoiceEngine {
    /// 8 kHz 采样，相位错开半个采样，避开 0（μ-law 的 ±0 会被网关统一成 0xFF）。
    static func tone(hertz: Double) -> [UInt8] {
        (0..<160).map { i in MuLaw.encode(Int16(8000 * sin(2 * Double.pi * hertz * (Double(i) + 0.5) / 8000))) }
    }

    static let tones = [tone(hertz: 1000), tone(hertz: 2000)]

    struct Stats: Sendable {
        var variant = 0
        var switchedAt: ContinuousClock.Instant?
        var toneFramesSent = 0
        var farFrames = 0
        var nonSilentFarFrames = 0
        /// 收到的和上行一模一样的帧（任一种音）。
        var echoFrames = 0
        /// 切换之后发的那种音第一次回来的时刻。
        var firstSwitchedEchoAt: ContinuousClock.Instant?
    }

    private let inner = LoopbackVoiceEngine(microphone: .silence)
    private let downstream = Mutex<(@Sendable (MicFrame) -> Void)?>(nil)
    private let counters = Mutex(Stats())

    init() {
        inner.onMicFrame = { [weak self] frame in self?.micFrame(frame) }
    }

    var snapshot: Stats { counters.withLock { $0 } }

    /// 改发另一种音，返回切换时刻。
    @discardableResult
    func switchTone() -> ContinuousClock.Instant {
        counters.withLock { s in
            s.variant = 1
            s.switchedAt = .now
            s.firstSwitchedEchoAt = nil
            return s.switchedAt!
        }
    }

    private func micFrame(_ frame: MicFrame) {
        guard let send = downstream.withLock({ $0 }) else { return }
        guard frame.kind != .muted else {
            send(frame)
            return
        }
        let variant = counters.withLock { s in
            s.toneFramesSent += 1
            return s.variant
        }
        send(MicFrame(sequence: frame.sequence, muLaw: Self.tones[variant], kind: .voice))
    }

    func start() throws { try inner.start() }
    func stop() { inner.stop() }
    var isRunning: Bool { inner.isRunning }
    var isMuted: Bool {
        get { inner.isMuted }
        set { inner.isMuted = newValue }
    }

    func enqueueFarEnd(seq: UInt32, muLaw: UnsafeRawBufferPointer) {
        let bytes = Array(muLaw)
        let silent = bytes.allSatisfy { $0 == 0xFF || $0 == 0x7F }
        let echoed = Self.tones.firstIndex(of: bytes)
        counters.withLock { s in
            s.farFrames += 1
            if !silent { s.nonSilentFarFrames += 1 }
            guard let echoed else { return }
            s.echoFrames += 1
            if echoed == 1, s.switchedAt != nil, s.firstSwitchedEchoAt == nil { s.firstSwitchedEchoAt = .now }
        }
        inner.enqueueFarEnd(seq: seq, muLaw: muLaw)
    }

    var onMicFrame: (@Sendable (MicFrame) -> Void)? {
        get { downstream.withLock { $0 } }
        set { downstream.withLock { $0 = newValue } }
    }

    var recordingSink: (any RecordingSink)? {
        get { inner.recordingSink }
        set { inner.recordingSink = newValue }
    }

    var stats: VoiceEngineStats { inner.stats }
}

// MARK: - 能被"拔线"的 socket

/// 真的 `NWCallSocket`，外面包一层：测试可以让某条连接像网络断了一样报 `.closed`，
/// 之后 `CallLink` 照常处理（关掉这条——发 1001 关闭帧——再在宽限期内重连接回）。
final class KillableSocketFactory: CallSocketFactory {
    private let made = Mutex<[KillableSocket]>([])

    var sockets: [KillableSocket] { made.withLock { $0 } }

    func makeSocket(url: URL, headers: [String: String], queue: DispatchQueue) -> any CallSocket {
        let socket = KillableSocket(inner: NWCallSocketFactory().makeSocket(url: url, headers: headers, queue: queue), queue: queue)
        made.withLock { $0.append(socket) }
        return socket
    }
}

final class KillableSocket: CallSocket, @unchecked Sendable {
    // 只在 queue 上访问（CallSocket 的约定）。
    private var handler: (@Sendable (CallSocketEvent) -> Void)?
    private let inner: any CallSocket
    private let queue: DispatchQueue
    private let closes = Mutex<[UInt16]>([])
    private let seen = Mutex<[Wire]>([])

    /// 线路上的一条二进制消息：方向、长度、第一个字节（明文模式下是 6.1 的类型字节）。
    struct Wire: Sendable, CustomStringConvertible {
        let sent: Bool
        let count: Int
        let first: UInt8?
        var description: String { "\(sent ? "→" : "←")\(count)B/\(first.map(String.init) ?? "-")" }
    }

    /// 这条连接上收发过的消息（核对帧格式、排查用）。
    var wire: [Wire] { seen.withLock { $0 } }

    init(inner: any CallSocket, queue: DispatchQueue) {
        self.inner = inner
        self.queue = queue
    }

    /// `CallLink` 关这条连接时用的关闭码。
    var closeCodes: [UInt16] { closes.withLock { $0 } }

    func start(_ handler: @escaping @Sendable (CallSocketEvent) -> Void) {
        self.handler = handler
        inner.start { [weak self] event in
            guard let self else { return }
            if case .message(let data) = event {
                self.seen.withLock { $0.append(Wire(sent: false, count: data.count, first: data.first)) }
            }
            self.handler?(event)
        }
    }

    func send(_ message: Data, completion: (@Sendable ((any Error)?) -> Void)?) {
        seen.withLock { $0.append(Wire(sent: true, count: message.count, first: message.first)) }
        inner.send(message, completion: completion)
    }

    func close(code: UInt16) {
        closes.withLock { $0.append(code) }
        handler = nil
        inner.close(code: code)
    }

    /// 让上层以为连接断了（不经过网络）。上层随后会调 `close(code:)`。
    func kill() {
        queue.async { [self] in
            let h = handler
            handler = nil
            h?(.closed(code: nil, reason: "killed by test"))
        }
    }
}
