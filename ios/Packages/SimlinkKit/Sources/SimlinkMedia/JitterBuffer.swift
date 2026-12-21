import Synchronization

/// 抖动缓冲的统计。
public struct JitterBufferStats: Sendable, Equatable {
    /// 现在缓冲里攒着多少（还没开始播放时是预缓冲里的量）。
    public var currentDelay: Duration
    /// 自适应的目标水位。
    public var targetDelay: Duration
    /// 播放中缓冲被吃空的次数（每次都会淡出、补静音、重新攒到目标水位）。
    public var underruns: Int
    /// 为了追回延迟丢掉的帧：低能量优先丢的、找不到低能量帧时强制丢的、超过硬上限整段跳过的（按帧折算）、缓冲满了放不下的。
    public var droppedFrames: Int
    /// `droppedFrames` 里属于低能量（静音、停顿）的帧。
    public var lowEnergyDrops: Int
    /// 按 seq 推算的上游缺帧（网关那边丢的，或接回通话前没收到的）。
    public var lostFrames: Int
    public var receivedFrames: Int

    public init(
        currentDelay: Duration = .zero, targetDelay: Duration = .zero, underruns: Int = 0, droppedFrames: Int = 0,
        lowEnergyDrops: Int = 0, lostFrames: Int = 0, receivedFrames: Int = 0
    ) {
        self.currentDelay = currentDelay
        self.targetDelay = targetDelay
        self.underruns = underruns
        self.droppedFrames = droppedFrames
        self.lowEnergyDrops = lowEnergyDrops
        self.lostFrames = lostFrames
        self.receivedFrames = receivedFrames
    }
}

/// 播放方向的自适应抖动缓冲。
///
/// 网络是 TCP（WebSocket）：帧不会乱序、不会丢，但会卡——卡一阵之后积压的帧一下子全到。
/// 所以这里不需要重排，要管的是水位：
/// - **目标水位**随到达抖动自适应，夹在 40–200 ms（`ArrivalJitterEstimator`）。
/// - **追延迟**：卡顿后的突发让积压远高于目标。积压在整个观察窗口（默认 600 ms）里都高出目标一个余量时，
///   开始丢后续到达的帧，优先丢低能量（静音、停顿）的；连续若干帧都找不到低能量帧就强制丢一帧。丢帧后下一帧的开头
///   从上一帧的末样本平滑过渡过去，免得接缝处咔哒一声。积压超过硬上限（默认 1 s）时直接让播放端跳过最旧的一段。
/// - **欠载**：播放端吃空了就从最后一个样本淡出到静音，然后等缓冲重新攒到目标水位再淡入继续播。
/// - **播放开始前**（CallKit 还没激活音频、渲染回调还没跑）：只留最近约 200 ms，开始播放时才放进环形缓冲。
///
/// 线程分工：
/// - 生产者（网络线程，同一时刻只有一个）调用 `enqueue`。所有记账（抖动估计、目标、丢帧决策、预缓冲）都在这一侧，
///   由一把只有生产者和控制方法会去拿的锁保护。
/// - 消费者（音频渲染回调）调用 `render`。它只碰环形缓冲、几个原子量和一块只属于它的状态内存：
///   不拿锁、不分配、不调用会阻塞的运行时函数，任意样本数都行。
/// - `startPlayout` / `stopPlayout` / `reset` / `stats` 在普通线程上调用。
///
/// 播放的开始和结束用"纪元"握手：`startPlayout` 发一个新纪元，渲染端第一次看到它时清掉环形缓冲里上一段播放剩下的旧样本、
/// 回一个确认；生产者看到确认后才把预缓冲放进环形缓冲。这样两边都不用越权去动对方的索引。
///
/// `@unchecked Sendable` 的依据：生产者状态在 `producer` 锁里；`producerScratch` / `staging` 只在那把锁里访问；
/// `renderState` 只由渲染端访问（同一时刻只有一个渲染线程，音频单元重建前后由停止 / 销毁建立先后关系）；
/// 其余共享量都是原子的；环形缓冲见 `SampleRing` 的约定。
public final class JitterBuffer: @unchecked Sendable {
    public struct Configuration: Sendable, Equatable {
        public var sampleRate = VoiceFormat.sampleRate
        /// 一帧的样本数（20 ms）。seq 每加一，时间就前进一帧。
        public var frameSamples = VoiceFormat.frameSamples
        public var minimumTarget: Duration = .milliseconds(40)
        public var maximumTarget: Duration = .milliseconds(200)
        /// 播放开始前只保留最近这么多。
        public var prePlayout: Duration = .milliseconds(200)
        /// 积压超过目标这么多才算"高"。
        public var catchUpMargin: Duration = .milliseconds(40)
        /// 积压要在这么长的整个窗口里都偏高，才开始丢帧。
        public var catchUpWindow: Duration = .milliseconds(600)
        /// 积压超过这个就不再一帧帧丢，直接跳到目标水位。
        public var hardLimit: Duration = .milliseconds(1_000)
        /// 追延迟时连续这么多帧都不是低能量帧，就强制丢一帧（积压越多，这个间隔越短，最短隔一帧）。
        public var forcedDropInterval = 8
        /// 平均绝对值低于这个的帧一定算低能量（约 -50 dBFS）。
        public var lowEnergyFloor = 100
        /// 平均绝对值低于长期平均的这个比例也算低能量。
        public var lowEnergyRatio = 0.25
        /// 淡入淡出、接缝过渡的长度（样本）。
        public var fadeSamples = 40
        /// 抖动估计的观察窗口（帧）和回落时间常数（帧）。
        public var jitterWindowFrames = 500
        public var jitterDecayFrames = 200.0

        public init() {}
    }

    public let configuration: Configuration

    let ring: SampleRing
    private let frameNanos: Int64
    private let minTargetSamples: Int
    private let maxTargetSamples: Int
    private let prePlayoutSamples: Int
    private let marginSamples: Int
    private let hardLimitSamples: Int
    private let windowNanos: UInt64
    private let maxFrameSamples: Int

    // 生产者 ↔ 消费者
    private let targetSamples: Atomic<Int>
    /// 生产者请求渲染端跳过的样本数（硬上限）。
    private let skipRequest = Atomic<Int>(0)
    /// 0 = 没在播放；否则是当前播放纪元。
    private let activeEpoch = Atomic<Int>(0)
    /// 渲染端已经接手的纪元。
    private let acknowledgedEpoch = Atomic<Int>(0)
    private let epochCounter = Atomic<Int>(0)
    /// 预缓冲里现有的样本数，只给统计用。
    private let stagedSamples = Atomic<Int>(0)

    // 统计
    private let underrunCount = Atomic<Int>(0)
    private let droppedCount = Atomic<Int>(0)
    private let lowEnergyDropCount = Atomic<Int>(0)
    private let lostCount = Atomic<Int>(0)
    private let receivedCount = Atomic<Int>(0)

    // 生产者私有
    private let producer: Mutex<ProducerState>
    private let producerScratch: UnsafeMutablePointer<Int16>
    private let staging: UnsafeMutablePointer<Int16>

    // 消费者私有
    private let renderState: UnsafeMutablePointer<RenderState>

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        let rate = configuration.sampleRate
        let frame = max(1, configuration.frameSamples)
        frameNanos = Int64(frame) * 1_000_000_000 / Int64(rate)
        minTargetSamples = max(1, configuration.minimumTarget.samples(at: rate))
        maxTargetSamples = max(minTargetSamples, configuration.maximumTarget.samples(at: rate))
        prePlayoutSamples = max(frame, configuration.prePlayout.samples(at: rate))
        marginSamples = max(0, configuration.catchUpMargin.samples(at: rate))
        hardLimitSamples = max(maxTargetSamples + 2 * frame, configuration.hardLimit.samples(at: rate))
        windowNanos = UInt64(max(0, configuration.catchUpWindow.nanoseconds))
        maxFrameSamples = frame * 6
        // 硬上限之外再留几帧和一个突发的余量，正常情况下永远写得进去。
        ring = SampleRing(minimumCapacity: hardLimitSamples + maxFrameSamples * 4)
        targetSamples = Atomic(minTargetSamples)
        producer = Mutex(ProducerState(
            estimator: ArrivalJitterEstimator(
                frameNanos: frameNanos,
                window: configuration.jitterWindowFrames,
                peakCap: Double(configuration.maximumTarget.nanoseconds),
                decayFrames: configuration.jitterDecayFrames
            ),
            window: UInt64(max(0, configuration.catchUpWindow.nanoseconds))
        ))
        producerScratch = .allocate(capacity: maxFrameSamples)
        producerScratch.initialize(repeating: 0, count: maxFrameSamples)
        staging = .allocate(capacity: prePlayoutSamples)
        staging.initialize(repeating: 0, count: prePlayoutSamples)
        renderState = .allocate(capacity: 1)
        renderState.initialize(to: RenderState())
    }

    deinit {
        producerScratch.deallocate()
        staging.deallocate()
        renderState.deinitialize(count: 1)
        renderState.deallocate()
    }

    // MARK: - 断线接回

    /// 换了一条下行连接（断线接回）后，送进引擎的 seq 从哪里接着编：`新连接上的 seq + 返回值`。
    ///
    /// 不能接着上一帧 +1：新连接上第一帧的到达时刻比"旧时间线上按 seq 推算的时刻"晚了整个断线时长，
    /// 抖动估计会把断线当成到达抖动，目标水位被钉在上限十几秒。这里故意跳过一大段（超过抖动估计判"时间线断了"的门限），
    /// 让估计从新连接的第一帧重新取基线；跳过的这段不计入 `lostFrames`。`lastSeq` 为 nil（还没收到过音频）时从 0 起。
    public static func downlinkBase(continuingAfter lastSeq: UInt32?) -> UInt32 {
        guard let lastSeq else { return 0 }
        return lastSeq &+ timelineBreakJump
    }

    /// 断线接回时 seq 跳过的帧数：比抖动估计的门限多出一截余量。
    static let timelineBreakJump = UInt32(ArrivalJitterEstimator.defaultMaximumGap + 1_000)

    // MARK: - 生产者（网络线程）

    /// 收到一帧 μ-law。`arrival` 是单调时钟的纳秒数（`MediaClock`）。
    public func enqueue(seq: UInt32, muLaw: UnsafeRawBufferPointer, arrival: UInt64) {
        let n = min(muLaw.count, maxFrameSamples)
        guard n > 0 else { return }
        producer.withLock { state in
            MuLaw.decode(UnsafeRawBufferPointer(rebasing: muLaw[0..<n]), into: producerScratch)
            accept(&state, seq: seq, count: n, arrival: arrival)
        }
    }

    /// 收到一帧线性 PCM（测试、回环用）。
    public func enqueue(seq: UInt32, samples: UnsafeBufferPointer<Int16>, arrival: UInt64) {
        let n = min(samples.count, maxFrameSamples)
        guard n > 0, let base = samples.baseAddress else { return }
        producer.withLock { state in
            producerScratch.update(from: base, count: n)
            accept(&state, seq: seq, count: n, arrival: arrival)
        }
    }

    private func accept(_ state: inout ProducerState, seq: UInt32, count n: Int, arrival: UInt64) {
        receivedCount.add(1, ordering: .relaxed)
        let lost = state.estimator.observe(seq: seq, arrival: arrival)
        if lost > 0 { lostCount.add(lost, ordering: .relaxed) }

        let rate = Double(configuration.sampleRate)
        let jitterSamples = Int(state.estimator.peak * rate / 1e9)
        let target = min(max(jitterSamples + 2 * configuration.frameSamples, minTargetSamples), maxTargetSamples)
        targetSamples.store(target, ordering: .relaxed)

        let energy = Self.meanMagnitude(producerScratch, count: n)
        let threshold = max(configuration.lowEnergyFloor, Int(state.averageEnergy * configuration.lowEnergyRatio))
        let isLowEnergy = energy < threshold
        // 长期平均约 2 秒的时间常数，跟得上说话人音量变化，又不会被一个停顿拉下来。
        state.averageEnergy += (Double(energy) - state.averageEnergy) / 100

        let active = activeEpoch.load(ordering: .acquiring)
        guard active != 0, acknowledgedEpoch.load(ordering: .acquiring) == active else {
            stage(&state, count: n)
            state.resetCatchUp()
            return
        }
        if state.stagedCount > 0 { flushStaging(&state) }

        var fill = max(0, ring.availableToRead - skipRequest.load(ordering: .relaxed))

        // 硬上限：长时间卡顿后的大突发，旧的那段已经没有意义，让渲染端直接跳到目标水位。
        if fill + n > hardLimitSamples {
            let skip = fill + n - target
            skipRequest.add(skip, ordering: .releasing)
            droppedCount.add(max(1, skip / configuration.frameSamples), ordering: .relaxed)
            fill -= skip
            state.resetCatchUp()
        }

        // 积压看最近一个窗口里的最小值：比瞬时值稳，不会被渲染回调的取数节奏骗到。
        // 整个窗口都高出目标一个余量才开始追；追到最小值回到目标附近（半帧以内）为止。
        let backlog = fill + n
        state.backlog.push(time: arrival, value: backlog)
        let windowMinimum = state.backlog.minimum
        if !state.catchingUp, state.backlog.covers(windowNanos, at: arrival), windowMinimum > target + marginSamples {
            state.catchingUp = true
        } else if state.catchingUp, windowMinimum <= target + n / 2 {
            state.catchingUp = false
        }

        // 追延迟：只在丢掉这帧之后缓冲仍不低于目标时才丢。
        if state.catchingUp, fill >= target {
            state.candidatesSinceDrop += 1
            // 欠得越多越不挑：差一两帧（时钟漂移）时耐心等停顿，卡顿后的大积压最多每三帧丢一帧。
            let owedFrames = max(0, windowMinimum - target) / configuration.frameSamples
            let interval = max(3, configuration.forcedDropInterval - owedFrames / 4)
            if isLowEnergy || state.candidatesSinceDrop >= interval {
                state.candidatesSinceDrop = 0
                state.needsBlend = true
                droppedCount.add(1, ordering: .relaxed)
                if isLowEnergy { lowEnergyDropCount.add(1, ordering: .relaxed) }
                return
            }
        } else {
            state.candidatesSinceDrop = 0
        }

        write(&state, count: n)
    }

    private func write(_ state: inout ProducerState, count n: Int) {
        // 整帧写不进去就整帧丢：半帧比丢一帧更难听。
        guard ring.availableToWrite >= n else {
            droppedCount.add(1, ordering: .relaxed)
            state.needsBlend = true
            return
        }
        if state.needsBlend {
            Self.blend(producerScratch, count: n, from: Float(state.lastWritten), length: configuration.fadeSamples)
            state.needsBlend = false
        }
        ring.write(producerScratch, count: n)
        state.lastWritten = producerScratch[n - 1]
    }

    /// 预缓冲：只留最近 `prePlayoutSamples` 个样本，环形覆盖最旧的。
    private func stage(_ state: inout ProducerState, count n: Int) {
        let capacity = prePlayoutSamples
        for i in 0..<n {
            let slot = (state.stagedHead + state.stagedCount) % capacity
            staging[slot] = producerScratch[i]
            if state.stagedCount < capacity {
                state.stagedCount += 1
            } else {
                state.stagedHead = (state.stagedHead + 1) % capacity
            }
        }
        stagedSamples.store(state.stagedCount, ordering: .relaxed)
    }

    private func flushStaging(_ state: inout ProducerState) {
        let capacity = prePlayoutSamples
        let first = min(state.stagedCount, capacity - state.stagedHead)
        ring.write(staging + state.stagedHead, count: first)
        if first < state.stagedCount {
            ring.write(staging, count: state.stagedCount - first)
        }
        let lastIndex = (state.stagedHead + state.stagedCount - 1) % capacity
        state.lastWritten = staging[lastIndex]
        state.needsBlend = false
        state.stagedHead = 0
        state.stagedCount = 0
        stagedSamples.store(0, ordering: .relaxed)
    }

    // MARK: - 消费者（渲染回调，实时）

    /// 取 `count` 个样本播放。实时安全：只有原子操作、指针读写和浮点运算。
    public func render(into output: UnsafeMutablePointer<Int16>, count: Int) {
        guard count > 0 else { return }
        let s = renderState
        let fade = configuration.fadeSamples
        let epoch = activeEpoch.load(ordering: .acquiring)
        guard epoch != 0 else {
            if !s.pointee.buffering { s.pointee.beginDecay(fade: fade) }
            s.pointee.buffering = true
            s.pointee.writeDecay(into: output, count: count, fade: fade)
            return
        }
        if epoch != s.pointee.epoch {
            // 新的一段播放：上一段剩下的都是旧声音。
            ring.discardAll()
            if !s.pointee.buffering { s.pointee.beginDecay(fade: fade) }
            s.pointee.epoch = epoch
            s.pointee.buffering = true
            acknowledgedEpoch.store(epoch, ordering: .releasing)
        }
        let skip = skipRequest.exchange(0, ordering: .acquiring)
        if skip > 0 {
            let skipped = ring.discard(skip)
            if skipped > 0, !s.pointee.buffering { s.pointee.beginBlend(from: s.pointee.hold, fade: fade) }
        }

        var done = 0
        while done < count {
            if s.pointee.buffering {
                guard ring.availableToRead >= max(1, targetSamples.load(ordering: .relaxed)) else {
                    s.pointee.writeDecay(into: output + done, count: count - done, fade: fade)
                    return
                }
                s.pointee.buffering = false
                s.pointee.beginBlend(from: s.pointee.hold, fade: fade)
            }
            let got = ring.read(into: output + done, count: count - done)
            if got > 0 {
                s.pointee.applyBlend(to: output + done, count: got)
                s.pointee.hold = Float(output[done + got - 1])
                done += got
            }
            if done < count {
                underrunCount.add(1, ordering: .relaxed)
                s.pointee.buffering = true
                s.pointee.beginDecay(fade: fade)
            }
        }
    }

    // MARK: - 控制（普通线程）

    /// 渲染回调要开始了（音频单元启动前调用）。之前攒的预缓冲会在渲染端接手后放进去。
    public func startPlayout() {
        let epoch = epochCounter.add(1, ordering: .relaxed).newValue
        activeEpoch.store(epoch, ordering: .releasing)
    }

    /// 渲染回调停了。之后到达的帧回到预缓冲模式。
    public func stopPlayout() {
        activeEpoch.store(0, ordering: .releasing)
    }

    /// 回到初始状态（下一通电话）。调用时渲染回调必须已经停了；不清环形缓冲，渲染端在下一个纪元开始时自己清。
    public func reset() {
        stopPlayout()
        producer.withLock { state in
            state = ProducerState(estimator: state.estimator, window: windowNanos)
            state.estimator.reset()
        }
        skipRequest.store(0, ordering: .relaxed)
        targetSamples.store(minTargetSamples, ordering: .relaxed)
        stagedSamples.store(0, ordering: .relaxed)
        underrunCount.store(0, ordering: .relaxed)
        droppedCount.store(0, ordering: .relaxed)
        lowEnergyDropCount.store(0, ordering: .relaxed)
        lostCount.store(0, ordering: .relaxed)
        receivedCount.store(0, ordering: .relaxed)
    }

    /// 是否在播放（渲染端已经接手当前纪元）。
    public var isPlaying: Bool {
        let active = activeEpoch.load(ordering: .acquiring)
        return active != 0 && acknowledgedEpoch.load(ordering: .acquiring) == active
    }

    public var stats: JitterBufferStats {
        let rate = configuration.sampleRate
        let buffered = isPlaying ? ring.availableToRead : stagedSamples.load(ordering: .relaxed)
        return JitterBufferStats(
            currentDelay: .samples(buffered, at: rate),
            targetDelay: .samples(targetSamples.load(ordering: .relaxed), at: rate),
            underruns: underrunCount.load(ordering: .relaxed),
            droppedFrames: droppedCount.load(ordering: .relaxed),
            lowEnergyDrops: lowEnergyDropCount.load(ordering: .relaxed),
            lostFrames: lostCount.load(ordering: .relaxed),
            receivedFrames: receivedCount.load(ordering: .relaxed)
        )
    }

    // MARK: - 工具

    static func meanMagnitude(_ samples: UnsafePointer<Int16>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        var sum = 0
        for i in 0..<count { sum += abs(Int(samples[i])) }
        return sum / count
    }

    /// 把开头 `length` 个样本从 `value` 线性过渡到原信号。
    static func blend(_ samples: UnsafeMutablePointer<Int16>, count: Int, from value: Float, length: Int) {
        let n = min(count, length)
        guard n > 0 else { return }
        for i in 0..<n {
            let w = Float(i + 1) / Float(length + 1)
            samples[i] = clampToInt16(value * (1 - w) + Float(samples[i]) * w)
        }
    }
}

// MARK: - 内部状态

@inline(__always)
func clampToInt16(_ value: Float) -> Int16 {
    if value >= 32767 { return .max }
    if value <= -32768 { return .min }
    return Int16(value)
}

private struct ProducerState {
    var estimator: ArrivalJitterEstimator
    var averageEnergy: Double = 0
    var stagedHead = 0
    var stagedCount = 0
    /// 最近一个追延迟窗口里的积压（到达时刻、写入后的水位）。
    var backlog = TrailingMinimum(window: 0)
    var catchingUp = false
    var candidatesSinceDrop = 0
    /// 上一帧被丢了，下一帧写入前要从 `lastWritten` 过渡。
    var needsBlend = false
    var lastWritten: Int16 = 0

    init(estimator: ArrivalJitterEstimator, window: UInt64) {
        self.estimator = estimator
        backlog = TrailingMinimum(window: window)
    }

    mutating func resetCatchUp() {
        backlog.reset()
        catchingUp = false
        candidatesSinceDrop = 0
    }
}

/// 只属于渲染线程的状态。放在一块手动分配的内存里，渲染路径上不经过类属性的独占性检查。
private struct RenderState {
    var epoch = 0
    /// 欠载或还没开始：输出静音，等攒够目标水位。
    var buffering = true
    /// 最近一个输出样本。
    var hold: Float = 0
    var decayFrom: Float = 0
    var decayPosition = Int.max
    var blendFrom: Float = 0
    var blendRemaining = 0
    var blendLength = 0

    mutating func beginDecay(fade: Int) {
        decayFrom = hold
        decayPosition = 0
        blendRemaining = 0
    }

    /// 从 `decayFrom` 线性淡出到 0，之后全是 0。
    mutating func writeDecay(into output: UnsafeMutablePointer<Int16>, count: Int, fade: Int) {
        for i in 0..<count {
            if decayPosition < fade {
                decayPosition += 1
                output[i] = clampToInt16(decayFrom * (1 - Float(decayPosition) / Float(fade)))
            } else {
                output[i] = 0
            }
        }
        hold = Float(output[count - 1])
    }

    mutating func beginBlend(from value: Float, fade: Int) {
        blendFrom = value
        blendRemaining = fade
        blendLength = fade
    }

    mutating func applyBlend(to samples: UnsafeMutablePointer<Int16>, count: Int) {
        var i = 0
        while blendRemaining > 0, i < count {
            let position = blendLength - blendRemaining + 1
            let w = Float(position) / Float(blendLength + 1)
            samples[i] = clampToInt16(blendFrom * (1 - w) + Float(samples[i]) * w)
            blendRemaining -= 1
            i += 1
        }
    }
}

/// 滑动时间窗口里的最小值（单调队列）。到达时刻按 10 ms 分桶，同一桶里只留最小的，
/// 所以卡顿后一次到达上百帧也不会把队列撑满：窗口 600 ms 最多 61 个桶。
struct TrailingMinimum {
    let window: UInt64
    private let bucket: UInt64 = 10_000_000
    private var times: [UInt64]
    private var values: [Int]
    private var head = 0
    private var count = 0
    /// 从什么时候开始连续观察的。
    private var start: UInt64?

    init(window: UInt64) {
        self.window = window
        let capacity = Int(window / 10_000_000) + 4
        times = Array(repeating: 0, count: capacity)
        values = Array(repeating: 0, count: capacity)
    }

    var minimum: Int { count > 0 ? values[head] : 0 }

    /// 已经连续观察了至少 `duration`。
    func covers(_ duration: UInt64, at time: UInt64) -> Bool {
        guard let start else { return false }
        return time &- start >= duration
    }

    mutating func push(time: UInt64, value: Int) {
        let capacity = times.count
        if start == nil { start = time }
        while count > 0, values[(head + count - 1) % capacity] >= value {
            count -= 1
        }
        if count > 0, time &- times[(head + count - 1) % capacity] < bucket {
            // 同一个桶里已经有更小的值。
        } else {
            if count == capacity {
                head = (head + 1) % capacity
                count -= 1
            }
            times[(head + count) % capacity] = time
            values[(head + count) % capacity] = value
            count += 1
        }
        while count > 1, time &- times[head] > window {
            head = (head + 1) % capacity
            count -= 1
        }
    }

    mutating func reset() {
        head = 0
        count = 0
        start = nil
    }
}
