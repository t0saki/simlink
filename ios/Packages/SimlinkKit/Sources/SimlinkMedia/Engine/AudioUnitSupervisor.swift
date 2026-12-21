import Dispatch
import Synchronization

/// 音频单元硬件一侧的格式。路由变了但这个没变时，语音处理单元自己会跟着新路由走，不用重建。
struct HardwareFormat: Equatable, Sendable, CustomStringConvertible {
    var sampleRate: Double
    var inputChannels: Int
    var outputChannels: Int

    var description: String { "\(Int(sampleRate)) Hz in\(inputChannels)/out\(outputChannels)" }
}

/// 音频单元的宿主：真机上是 `VoiceProcessingEngine` 的语音处理单元，测试里是假的。只在监管者所在的队列上调用。
protocol AudioUnitHost: AnyObject {
    /// 建好并启动音频单元。失败时抛错，不留半个单元。
    func buildUnit() throws
    /// 停下并销毁音频单元。没有时是空操作。
    func teardownUnit()
    /// 会话现在的硬件格式。
    var hardwareFormat: HardwareFormat { get }
    /// 会话的类别是不是通话用的。媒体服务重置后会话回到默认类别，app 重新设好之前建出来的单元收不到麦克风。
    var isSessionReady: Bool { get }
}

/// 监管者用的时钟和定时：真机上是控制队列的 `asyncAfter`，测试里手动拨。
protocol SupervisorTimer: Sendable {
    func now() -> UInt64
    /// `delay` 纳秒后在监管者所在的队列上调用 `body`。
    func schedule(after delay: UInt64, _ body: @escaping @Sendable () -> Void)
}

/// 控制队列上的 `asyncAfter`。
struct QueueSupervisorTimer: SupervisorTimer {
    let queue: DispatchQueue
    let clock: any MediaClock

    func now() -> UInt64 { clock.now() }

    func schedule(after delay: UInt64, _ body: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(min(delay, UInt64(Int.max)))), execute: body)
    }
}

/// 音频单元什么时候建、什么时候重建、失败了怎么重试。不碰 Core Audio，判断都在这里，真机上的引擎只负责执行。
///
/// 规则：
/// - **启动或重建失败不放弃**：只要还在运行，就按递增的间隔（0.25 s 起，翻倍，封顶 4 s）一直重试。
///   重试期间泵照常发补的静音帧；再收到 `start()`（会话又被激活了）或任何路由通知会提前重试。
/// - **媒体服务重置**：旧单元已经失效，`resetDelay` 后强制重建。重建前先确认会话类别已经由 app 重新设好
///   （app 的 `CallAudioSession` 观察同一条通知重设类别）；没设好就当作一次失败，按上面的间隔重试。
/// - **路由变化只比较硬件格式**：不看通知的原因，合并 `coalesce` 内的通知后比较硬件格式（采样率、声道数），
///   变了才重建。插拔耳机、蓝牙设备进出范围、选中的麦克风换了数据源，格式没变就不打断通话。
/// - **刚建好时不急着判断**：建好后 `settle` 内到的通知（多半是建单元本身引起的）推迟到这段时间结束再比较，
///   格式没变就什么都不做，不会"重建 → 通知 → 重建"循环。
/// - **重建限速**：因为格式变化而重建，两次之间至少隔 `rebuildSpacing`；短时间里接连重建时间隔翻倍，封顶 `rebuildSpacingMaximum`。
///
/// 只在一条串行队列上使用（`@unchecked Sendable` 的依据：状态只在那条队列上读写，定时回调也排在那条队列上）。
final class AudioUnitSupervisor: @unchecked Sendable {
    struct Policy: Sendable {
        var coalesce: Duration = .milliseconds(150)
        var settle: Duration = .milliseconds(500)
        var resetDelay: Duration = .milliseconds(200)
        var retryInitial: Duration = .milliseconds(250)
        var retryMaximum: Duration = .seconds(4)
        var rebuildSpacing: Duration = .seconds(1)
        var rebuildSpacingMaximum: Duration = .seconds(8)
        /// 这么久没有重建过，接连重建的计数清零。
        var quietPeriod: Duration = .seconds(10)
    }

    private let host: any AudioUnitHost
    private let timer: any SupervisorTimer
    private let policy: Policy

    private(set) var isRunning = false
    private(set) var isUnitUp = false
    /// 运行以来重建成功的次数（不含第一次建好）。任意线程可读。
    var rebuilds: Int { rebuildCount.load(ordering: .relaxed) }
    /// 连续失败的次数；建好后清零。任意线程可读。
    var failureStreak: Int { failureCount.load(ordering: .relaxed) }
    private let rebuildCount = Atomic<Int>(0)
    private let failureCount = Atomic<Int>(0)

    private var builtFormat: HardwareFormat?
    private var lastBuildAt: UInt64?
    private var lastRebuildAt: UInt64?
    /// 短时间里接连重建的次数，用来拉长重建间隔。
    private var recentRebuilds = 0
    private var everBuilt = false
    /// 媒体服务重置过：不管格式变没变都要重建。
    private var needsRebuild = false
    /// 排着的那次检查在什么时候；更早的请求会把它提前，更晚的不会推迟它（通知不断时也不会一直拖下去）。
    private var pendingAt: UInt64?
    private var generation = 0
    private var lastAttemptAt: UInt64?

    init(host: any AudioUnitHost, timer: any SupervisorTimer, policy: Policy = Policy()) {
        self.host = host
        self.timer = timer
        self.policy = policy
    }

    // MARK: - 输入

    /// 开始运行并马上建单元。已经在运行时：单元没建起来就马上再试一次（会话可能刚被重新激活）。
    func start() {
        if isRunning {
            if !isUnitUp || needsRebuild { requestCheck(at: timer.now()) }
            return
        }
        isRunning = true
        attempt(at: timer.now())
    }

    /// 停下：拆掉单元，排着的检查作废，回到初始状态。
    func stop() {
        generation += 1
        host.teardownUnit()
        isRunning = false
        isUnitUp = false
        rebuildCount.store(0, ordering: .relaxed)
        failureCount.store(0, ordering: .relaxed)
        builtFormat = nil
        lastBuildAt = nil
        lastRebuildAt = nil
        recentRebuilds = 0
        everBuilt = false
        needsRebuild = false
        pendingAt = nil
        lastAttemptAt = nil
    }

    /// 收到路由变化通知（不论原因）。
    func routeDidChange() {
        guard isRunning else { return }
        let now = timer.now()
        var at = now + policy.coalesce.nanos
        if !isUnitUp, let lastAttempt = lastAttemptAt {
            // 单元没建起来：通知可以让重试提前，但两次尝试至少隔 retryInitial。
            at = max(at, lastAttempt + policy.retryInitial.nanos)
        }
        requestCheck(at: at)
    }

    /// 收到媒体服务重置通知。
    func mediaServicesDidReset() {
        guard isRunning else { return }
        needsRebuild = true
        requestCheck(at: timer.now() + policy.resetDelay.nanos)
    }

    // MARK: - 判断

    private func requestCheck(at deadline: UInt64) {
        if let pendingAt, pendingAt <= deadline { return }
        pendingAt = deadline
        generation += 1
        let generation = self.generation
        let now = timer.now()
        timer.schedule(after: deadline > now ? deadline - now : 0) { [weak self] in
            guard let self, self.generation == generation else { return }
            self.pendingAt = nil
            self.check()
        }
    }

    private func check() {
        guard isRunning else { return }
        let now = timer.now()
        if !isUnitUp || needsRebuild {
            if isUnitUp {
                MediaLog.engine.notice("媒体服务重置，重建语音单元")
            }
            host.teardownUnit()
            isUnitUp = false
            attempt(at: now)
            return
        }
        let current = host.hardwareFormat
        guard let builtFormat, current != builtFormat else { return }
        if let lastBuildAt, now < lastBuildAt + policy.settle.nanos {
            requestCheck(at: lastBuildAt + policy.settle.nanos)
            return
        }
        if let lastRebuildAt {
            let earliest = lastRebuildAt + rebuildSpacing(at: now).nanos
            if now < earliest {
                requestCheck(at: earliest)
                return
            }
        }
        MediaLog.engine.info("硬件格式变了（\(builtFormat.description, privacy: .public) → \(current.description, privacy: .public)），重建语音单元")
        host.teardownUnit()
        isUnitUp = false
        attempt(at: now)
    }

    private func attempt(at now: UInt64) {
        lastAttemptAt = now
        guard host.isSessionReady else {
            failed(at: now, reason: "会话类别还不是通话用的")
            return
        }
        do {
            try host.buildUnit()
        } catch {
            failed(at: now, reason: String(describing: error))
            return
        }
        isUnitUp = true
        needsRebuild = false
        failureCount.store(0, ordering: .relaxed)
        builtFormat = host.hardwareFormat
        lastBuildAt = now
        if everBuilt {
            rebuildCount.add(1, ordering: .relaxed)
            if let lastRebuildAt, now - lastRebuildAt > policy.quietPeriod.nanos { recentRebuilds = 0 }
            recentRebuilds += 1
            lastRebuildAt = now
            MediaLog.engine.info("语音单元已重建（\(self.builtFormat?.description ?? "", privacy: .public)）")
        } else {
            everBuilt = true
            MediaLog.engine.info("语音单元已启动（\(self.builtFormat?.description ?? "", privacy: .public)）")
        }
    }

    private func failed(at now: UInt64, reason: String) {
        isUnitUp = false
        let streak = failureCount.add(1, ordering: .relaxed).newValue
        let delay = retryDelay(after: streak)
        MediaLog.engine.error(
            "建语音单元失败（连续第 \(streak, privacy: .public) 次，\(delay.nanos / 1_000_000, privacy: .public) ms 后重试）：\(reason, privacy: .public)"
        )
        requestCheck(at: now + delay.nanos)
    }

    /// 第 n 次失败之后等多久：retryInitial × 2^(n-1)，封顶 retryMaximum。
    func retryDelay(after failures: Int) -> Duration {
        let shift = min(max(failures - 1, 0), 16)
        return min(policy.retryInitial * (1 << shift), policy.retryMaximum)
    }

    /// 因为格式变化而重建的最小间隔：短时间里接连重建时翻倍。
    private func rebuildSpacing(at now: UInt64) -> Duration {
        var recent = recentRebuilds
        if let lastRebuildAt, now - lastRebuildAt > policy.quietPeriod.nanos { recent = 0 }
        let shift = min(max(recent - 1, 0), 16)
        return min(policy.rebuildSpacing * (1 << shift), policy.rebuildSpacingMaximum)
    }
}

extension Duration {
    fileprivate var nanos: UInt64 { UInt64(max(0, nanoseconds)) }
}
