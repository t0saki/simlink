import Dispatch
import Synchronization

/// 一个引擎里音频线程和普通线程之间的全部缓冲，以及两边各自的入口。
///
/// ```
/// 网络线程 ──enqueue──▶ JitterBuffer ──render──▶ 渲染回调 ──▶ 扬声器
///                                                  │ farEndTap（同一批样本）
///                                                  ▼
/// 麦克风 ──输入回调──▶ captureMic ──▶ uplink ──泵──▶ UplinkFramer ──▶ onMicFrame
///                                  └─ 与 farEndTap 饱和相加 ──▶ recording ──录音队列──▶ RecordingSink
/// ```
///
/// 实时入口 `renderFarEnd` / `captureMic` 只用环形缓冲、原子量和初始化时分配好的暂存区。
/// 泵入口 `pumpTick` 在普通线程上运行，可以分配、拿锁。录音落盘（`write(2)`、定期 `fsync`）走另一条队列上的
/// `drainRecording`：磁盘卡顿只会让 `recording` 积压（满了丢录音样本），不会耽搁上行分帧。
///
/// `@unchecked Sendable` 的依据：每个环形缓冲各有固定的一个生产者和一个消费者（见上图和各属性注释）；
/// `tapScratch` / `mixScratch` 只在输入回调里用；分帧器只在 `pump` 锁里用，录音暂存区只在 `drain` 锁里用；其余是原子量或不可变。
final class MediaPipeline: @unchecked Sendable {
    /// 一次回调最多处理这么多样本；更大的回调按块处理（8 kHz 下实际每次只有几十到几百个）。
    static let maxSlice = 4_096

    let jitter: JitterBuffer
    /// 生产者：输入回调；消费者：泵。
    let uplink: SampleRing
    /// 生产者：渲染回调；消费者：输入回调。
    let farEndTap: SampleRing
    /// 生产者：输入回调；消费者：录音队列（`drainRecording`）。约 4 秒，录音落盘卡住时先积压在这里。
    let recording: SampleRing
    let muted = Atomic<Bool>(false)
    private let micOverflow = Atomic<Int>(0)
    /// farEndTap 最多留这么多（约 120 ms）。输入和输出回调的样本数长期是平衡的，这只防两边节奏错开时越积越多。
    private let maxTapBacklog = 960

    private let tapScratch: UnsafeMutablePointer<Int16>
    private let mixScratch: UnsafeMutablePointer<Int16>

    private let pump: Mutex<UplinkFramer>
    private let drain: Mutex<[Int16]>

    init(jitter: JitterBuffer.Configuration = .init()) {
        self.jitter = JitterBuffer(configuration: jitter)
        // 上行最多积压 4 帧就会被泵丢掉；留足一次大回调和泵偶尔迟到的余量。
        uplink = SampleRing(minimumCapacity: 8_192)
        farEndTap = SampleRing(minimumCapacity: 8_192)
        recording = SampleRing(minimumCapacity: 32_768)
        tapScratch = .allocate(capacity: Self.maxSlice)
        tapScratch.initialize(repeating: 0, count: Self.maxSlice)
        mixScratch = .allocate(capacity: Self.maxSlice)
        mixScratch.initialize(repeating: 0, count: Self.maxSlice)
        pump = Mutex(UplinkFramer())
        drain = Mutex(Array(repeating: 0, count: Self.maxSlice))
        // 编解码表在这里建好，不留到第一帧。
        _ = MuLaw.encode(0)
        _ = MuLaw.decode(MuLaw.silence)
    }

    deinit {
        tapScratch.deallocate()
        mixScratch.deallocate()
    }

    // MARK: - 实时入口

    /// 渲染回调：取对方的声音播放，同一批样本留一份给录音混音。
    func renderFarEnd(into output: UnsafeMutablePointer<Int16>, count: Int) {
        jitter.render(into: output, count: count)
        farEndTap.write(output, count: count)
    }

    /// 输入回调：麦克风（语音处理之后）的样本。送上行，并和对方的声音混进录音。
    func captureMic(_ samples: UnsafeMutablePointer<Int16>, count: Int) {
        guard count > 0 else { return }
        if muted.load(ordering: .relaxed) {
            // 音频单元的静音属性之外再兜一层：静音时上行和录音里都不能有本机的声音。
            samples.update(repeating: 0, count: count)
        }
        let written = uplink.write(samples, count: count)
        if written < count { micOverflow.add(count - written, ordering: .relaxed) }

        var offset = 0
        while offset < count {
            let n = min(count - offset, Self.maxSlice)
            let got = farEndTap.read(into: tapScratch, count: n)
            if got < n { (tapScratch + got).update(repeating: 0, count: n - got) }
            SampleMixer.mix(samples + offset, tapScratch, count: n, into: mixScratch)
            recording.write(mixScratch, count: n)
            offset += n
        }
        let backlog = farEndTap.availableToRead
        if backlog > maxTapBacklog { farEndTap.discard(backlog - maxTapBacklog) }
    }

    // MARK: - 泵（普通线程）

    /// 推进上行节奏。`emit` 在调用方线程上同步调用。不碰录音：录音落盘可能卡，不能拖住上行。
    func pumpTick(now: UInt64, emit: (MicFrame) -> Void) {
        let isMuted = muted.load(ordering: .relaxed)
        pump.withLock { framer in
            framer.tick(now: now, ring: uplink, muted: isMuted, emit: emit)
        }
    }

    /// 把积压的录音混音交给 `sink`（为 nil 时丢弃）。在录音队列上调用，和 `pumpTick` 互不等待。
    func drainRecording(sink: (any RecordingSink)?) {
        drain.withLock { scratch in
            scratch.withUnsafeMutableBufferPointer { buffer in
                let base = buffer.baseAddress!
                while true {
                    let n = recording.read(into: base, count: buffer.count)
                    guard n > 0 else { break }
                    sink?.append(UnsafeBufferPointer(start: base, count: n))
                }
            }
        }
    }

    /// 回到初始状态。调用时音频回调、泵和录音队列都必须已经停了（它们的消费者一侧在这里被接手）。
    func reset() {
        jitter.reset()
        uplink.discardAll()
        farEndTap.discardAll()
        recording.discardAll()
        micOverflow.store(0, ordering: .relaxed)
        pump.withLock { $0.reset() }
    }

    var uplinkStats: UplinkStats {
        pump.withLock { $0.stats }
    }

    var micOverflowSamples: Int {
        micOverflow.load(ordering: .relaxed)
    }
}

/// 两种引擎共用的部分：流水线、回调的存放处、泵和录音的定时器。
///
/// 泵（上行分帧）和录音落盘各在自己的队列上：录音写盘、`fsync` 卡住时上行照常按 20 ms 发帧。
final class EngineCore: Sendable {
    let pipeline: MediaPipeline
    let clock: any MediaClock
    private let handlers = Mutex<Handlers>(Handlers())
    private let timers = Mutex<Timers>(Timers())
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Bool>()
    private let recordingQueue: DispatchQueue
    private let recordingKey = DispatchSpecificKey<Bool>()
    /// 泵的间隔。比帧长短一半，上行帧最多晚 10 ms 发出。
    private let interval: DispatchTimeInterval = .milliseconds(10)
    /// 录音落盘的间隔。`recording` 能攒约 4 秒，这个间隔只影响一次写多少。
    private let recordingInterval: DispatchTimeInterval = .milliseconds(40)

    private struct Timers: ~Copyable {
        var pump: (any DispatchSourceTimer)?
        var recording: (any DispatchSourceTimer)?
    }

    private struct Handlers {
        var micFrame: (@Sendable (MicFrame) -> Void)?
        var sink: (any RecordingSink)?
        var beforeTick: (@Sendable (UInt64) -> Void)?
    }

    init(pipeline: MediaPipeline, clock: any MediaClock, label: String) {
        self.pipeline = pipeline
        self.clock = clock
        queue = DispatchQueue(label: label, qos: .userInteractive)
        queue.setSpecific(key: queueKey, value: true)
        recordingQueue = DispatchQueue(label: label + ".recording", qos: .utility)
        recordingQueue.setSpecific(key: recordingKey, value: true)
    }

    var onMicFrame: (@Sendable (MicFrame) -> Void)? {
        get { handlers.withLock { $0.micFrame } }
        set { handlers.withLock { $0.micFrame = newValue } }
    }

    var recordingSink: (any RecordingSink)? {
        get { handlers.withLock { $0.sink } }
        set { handlers.withLock { $0.sink = newValue } }
    }

    /// 每拍在推进上行之前调用（回环引擎在这里模拟声卡）。
    func setBeforeTick(_ hook: (@Sendable (UInt64) -> Void)?) {
        handlers.withLock { $0.beforeTick = hook }
    }

    /// 推进一拍上行。由定时器在泵队列上调用；测试里可以直接调用（不要和定时器同时用）。
    func tick(now: UInt64) {
        let (micFrame, beforeTick) = handlers.withLock { ($0.micFrame, $0.beforeTick) }
        beforeTick?(now)
        pipeline.pumpTick(now: now, emit: { frame in micFrame?(frame) })
    }

    /// 把录音混音交给 `recordingSink`。由录音定时器在录音队列上调用；测试里可以直接调用（不要和定时器同时用）。
    func drainRecording() {
        let sink = handlers.withLock { $0.sink }
        pipeline.drainRecording(sink: sink)
    }

    func startTimer() {
        timers.withLock { timers in
            if timers.pump == nil {
                let source = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
                source.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
                source.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.tick(now: self.clock.now())
                }
                source.resume()
                timers.pump = source
            }
            if timers.recording == nil {
                let source = DispatchSource.makeTimerSource(queue: recordingQueue)
                source.schedule(deadline: .now(), repeating: recordingInterval, leeway: .milliseconds(10))
                source.setEventHandler { [weak self] in self?.drainRecording() }
                source.resume()
                timers.recording = source
            }
        }
    }

    /// 停掉两个定时器，并等正在跑的那一拍结束（在对应队列上调用时不等那一条）。
    func stopTimer() {
        let (pump, recording) = timers.withLock { timers in
            defer { timers.pump = nil; timers.recording = nil }
            return (timers.pump, timers.recording)
        }
        pump?.cancel()
        recording?.cancel()
        if pump != nil, DispatchQueue.getSpecific(key: queueKey) != true {
            queue.sync {}
        }
        if recording != nil, DispatchQueue.getSpecific(key: recordingKey) != true {
            recordingQueue.sync {}
        }
    }
}
