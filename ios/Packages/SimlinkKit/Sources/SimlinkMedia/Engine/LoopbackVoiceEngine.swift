import Synchronization

/// 不碰音频硬件的语音引擎：用时钟模拟一块 8 kHz 的"声卡"，渲染和采集都在泵队列上发生。
///
/// 用途：macOS 上的测试、模拟器和 app 内界面模式下的开发（没有真实音频，但上行节奏、静音帧、
/// 抖动缓冲统计、录音混音全都照常工作）。和 `VoiceProcessingEngine` 共用同一条流水线，行为一致。
///
/// - `.silence`：麦克风永远是静音（上行发的都是 μ-law 静音，录音里只有对方的声音）。
/// - `.echo`：把刚播放的对方声音原样当成麦克风输入，上行就是回声，用来端到端验证链路。
public final class LoopbackVoiceEngine: VoiceEngine {
    public enum Microphone: Sendable {
        case silence
        case echo
    }

    private let core: EngineCore
    private let microphone: Microphone
    private let runsTimer: Bool
    private let device = Mutex<DeviceState>(DeviceState())

    private struct DeviceState: ~Copyable {
        var isRunning = false
        var anchor: UInt64 = 0
        var consumed: Int64 = 0
        var far = [Int16](repeating: 0, count: MediaPipeline.maxSlice)
        var mic = [Int16](repeating: 0, count: MediaPipeline.maxSlice)
    }

    /// - Parameters:
    ///   - clock: 模拟声卡和上行节奏用的时钟。
    ///   - runsTimer: 为 false 时不起定时器，由调用方用 `tick()` 手动推进（测试里配合 `ManualMediaClock`）。
    public init(
        microphone: Microphone = .silence,
        jitter: JitterBuffer.Configuration = .init(),
        clock: any MediaClock = SystemMediaClock(),
        runsTimer: Bool = true
    ) {
        core = EngineCore(pipeline: MediaPipeline(jitter: jitter), clock: clock, label: "SimlinkMedia.loopback.pump")
        self.microphone = microphone
        self.runsTimer = runsTimer
        core.setBeforeTick { [weak self] now in self?.advanceDevice(to: now) }
    }

    public func start() throws {
        let started = device.withLock { state in
            guard !state.isRunning else { return false }
            state.isRunning = true
            state.anchor = core.clock.now()
            state.consumed = 0
            return true
        }
        guard started else { return }
        core.pipeline.jitter.startPlayout()
        if runsTimer { core.startTimer() }
    }

    public func stop() {
        core.stopTimer()
        device.withLock { $0.isRunning = false }
        core.pipeline.reset()
    }

    public var isRunning: Bool {
        device.withLock { $0.isRunning }
    }

    public var isMuted: Bool {
        get { core.pipeline.muted.load(ordering: .relaxed) }
        set { core.pipeline.muted.store(newValue, ordering: .relaxed) }
    }

    public func enqueueFarEnd(seq: UInt32, muLaw: UnsafeRawBufferPointer) {
        core.pipeline.jitter.enqueue(seq: seq, muLaw: muLaw, arrival: core.clock.now())
    }

    public var onMicFrame: (@Sendable (MicFrame) -> Void)? {
        get { core.onMicFrame }
        set { core.onMicFrame = newValue }
    }

    public var recordingSink: (any RecordingSink)? {
        get { core.recordingSink }
        set { core.recordingSink = newValue }
    }

    public var stats: VoiceEngineStats {
        VoiceEngineStats(
            playout: core.pipeline.jitter.stats,
            uplink: core.pipeline.uplinkStats,
            micOverflowSamples: core.pipeline.micOverflowSamples,
            rebuilds: 0
        )
    }

    /// 按时钟的当前时刻推进一拍，并把录音混音交给 `recordingSink`（`runsTimer == false` 时使用）。没在运行时是空操作。
    public func tick() {
        guard isRunning else { return }
        core.tick(now: core.clock.now())
        core.drainRecording()
    }

    /// 模拟声卡：从上次推进到 `now` 之间该播放多少样本，就渲染多少，再按麦克风模式采集同样多。
    private func advanceDevice(to now: UInt64) {
        let pipeline = core.pipeline
        let echo = microphone == .echo
        device.withLock { state in
            guard state.isRunning, now > state.anchor else { return }
            let rate = Int64(VoiceFormat.sampleRate)
            let due = Int64((now - state.anchor) / 1_000) * rate / 1_000_000
            var pending = due - state.consumed
            // 泵被耽搁了一秒以上：不去补渲染那么多，和真实声卡一样直接往前走。
            if pending > rate {
                state.consumed = due - rate
                pending = rate
            }
            while pending > 0 {
                let n = Int(min(pending, Int64(MediaPipeline.maxSlice)))
                state.far.withUnsafeMutableBufferPointer { far in
                    state.mic.withUnsafeMutableBufferPointer { mic in
                        pipeline.renderFarEnd(into: far.baseAddress!, count: n)
                        if echo {
                            mic.baseAddress!.update(from: far.baseAddress!, count: n)
                        } else {
                            mic.baseAddress!.update(repeating: 0, count: n)
                        }
                        pipeline.captureMic(mic.baseAddress!, count: n)
                    }
                }
                pending -= Int64(n)
                state.consumed += Int64(n)
            }
        }
    }
}
