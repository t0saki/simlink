import Foundation
import Testing
@testable import SimlinkMedia

/// 手动拨的定时器：`advance` 按截止时刻顺序执行到期的回调，执行时 `now()` 就是那个截止时刻。单线程使用。
final class ManualSupervisorTimer: SupervisorTimer, @unchecked Sendable {
    private var current: UInt64 = 0
    private var tasks: [(deadline: UInt64, order: Int, body: @Sendable () -> Void)] = []
    private var counter = 0

    func now() -> UInt64 { current }

    func schedule(after delay: UInt64, _ body: @escaping @Sendable () -> Void) {
        counter += 1
        tasks.append((current + delay, counter, body))
    }

    func advance(by duration: Duration) {
        let end = current + UInt64(duration.nanoseconds)
        while let next = tasks.enumerated().filter({ $0.element.deadline <= end })
            .min(by: { ($0.element.deadline, $0.element.order) < ($1.element.deadline, $1.element.order) }) {
            tasks.remove(at: next.offset)
            current = max(current, next.element.deadline)
            next.element.body()
        }
        current = end
    }

    var pendingCount: Int { tasks.count }
}

/// 假的音频单元宿主：记下每次尝试的时刻，可以让前几次失败、让会话类别没设好、让建单元本身引出一条路由通知。
final class FakeUnitHost: AudioUnitHost, @unchecked Sendable {
    struct BuildError: Error {}

    let timer: ManualSupervisorTimer
    var hardwareFormat = HardwareFormat(sampleRate: 48_000, inputChannels: 1, outputChannels: 1)
    var isSessionReady = true
    /// 接下来这么多次 `buildUnit` 失败。
    var failuresRemaining = 0
    private(set) var attempts: [UInt64] = []
    private(set) var builds: [UInt64] = []
    private(set) var teardowns = 0
    private(set) var isUp = false
    /// 建好之后调用（模拟建单元本身引出的路由通知）。
    var afterBuild: (() -> Void)?

    init(timer: ManualSupervisorTimer) {
        self.timer = timer
    }

    func buildUnit() throws {
        precondition(!isUp, "建之前必须先拆")
        attempts.append(timer.now())
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw BuildError()
        }
        isUp = true
        builds.append(timer.now())
        afterBuild?()
    }

    func teardownUnit() {
        if isUp { teardowns += 1 }
        isUp = false
    }
}

@Suite("音频单元的建、重建与重试")
struct AudioUnitSupervisorTests {
    static let ms: UInt64 = 1_000_000

    let timer = ManualSupervisorTimer()
    let host: FakeUnitHost
    let supervisor: AudioUnitSupervisor

    init() {
        host = FakeUnitHost(timer: timer)
        supervisor = AudioUnitSupervisor(host: host, timer: timer)
    }

    // MARK: - 启动、重建失败

    @Test("启动时建不起来：照样进入运行状态，按 250 ms 起翻倍的间隔重试，建好后失败计数清零")
    func startFailureRetries() {
        host.failuresRemaining = 3
        supervisor.start()
        #expect(supervisor.isRunning)
        #expect(!supervisor.isUnitUp)
        #expect(supervisor.failureStreak == 1)

        timer.advance(by: .seconds(5))
        #expect(host.attempts == [0, 250 * Self.ms, 750 * Self.ms, 1_750 * Self.ms])
        #expect(supervisor.isUnitUp)
        #expect(supervisor.failureStreak == 0)
        #expect(supervisor.rebuilds == 0, "第一次建好不算重建")
        #expect(timer.pendingCount == 0)
    }

    @Test("一直建不起来也不放弃：间隔封顶 4 秒，一分钟后条件恢复了照样建好")
    func retriesNeverGiveUp() {
        host.failuresRemaining = .max
        supervisor.start()
        timer.advance(by: .seconds(60))
        let gaps = zip(host.attempts.dropFirst(), host.attempts).map { ($0 - $1) / Self.ms }
        #expect(gaps.prefix(5) == [250, 500, 1_000, 2_000, 4_000])
        #expect(gaps.dropFirst(4).allSatisfy { $0 == 4_000 })
        #expect(host.attempts.count >= 18)
        #expect(supervisor.failureStreak == host.attempts.count)

        host.failuresRemaining = 0
        timer.advance(by: .seconds(4))
        #expect(supervisor.isUnitUp)
        #expect(supervisor.failureStreak == 0)
    }

    @Test("单元没建起来时再调 start()（会话又被激活了）：马上再试，不等退避")
    func startAgainRetriesNow() {
        host.failuresRemaining = 5
        supervisor.start()
        timer.advance(by: .milliseconds(800))
        let tried = host.attempts.count
        host.failuresRemaining = 0
        supervisor.start()
        timer.advance(by: .zero)
        #expect(host.attempts.count == tried + 1)
        #expect(supervisor.isUnitUp)

        // 已经建好时再调 start() 是空操作。
        supervisor.start()
        timer.advance(by: .seconds(1))
        #expect(host.builds.count == 1)
    }

    @Test("中途重建失败：按同样的退避一直重试，直到建好")
    func rebuildFailureRetries() {
        supervisor.start()
        timer.advance(by: .seconds(2))
        host.hardwareFormat.sampleRate = 16_000
        host.failuresRemaining = 6
        supervisor.routeDidChange()
        timer.advance(by: .seconds(30))
        #expect(host.attempts.count == 1 + 7)
        #expect(supervisor.isUnitUp)
        #expect(supervisor.rebuilds == 1)
    }

    @Test("单元没建起来时，路由通知让重试提前，但两次尝试至少隔 250 ms")
    func routeNotificationAdvancesRetry() {
        host.failuresRemaining = 4
        supervisor.start()
        timer.advance(by: .milliseconds(1_800))
        // 第 4 次失败在 1750 ms，下一次本来排在 3750 ms。
        #expect(host.attempts.last == 1_750 * Self.ms)
        host.failuresRemaining = 0
        supervisor.routeDidChange()
        timer.advance(by: .milliseconds(300))
        #expect(host.attempts.last == 2_000 * Self.ms)
        #expect(supervisor.isUnitUp)
    }

    @Test("stop() 之后排着的重试作废，单元拆掉，计数清零")
    func stopCancelsRetries() {
        host.failuresRemaining = .max
        supervisor.start()
        timer.advance(by: .seconds(1))
        let tried = host.attempts.count
        supervisor.stop()
        timer.advance(by: .seconds(30))
        #expect(host.attempts.count == tried)
        #expect(!supervisor.isRunning)
        #expect(supervisor.failureStreak == 0)

        host.failuresRemaining = 0
        supervisor.start()
        #expect(supervisor.isUnitUp)
        supervisor.stop()
        #expect(!host.isUp)
    }

    // MARK: - 路由变化

    @Test("路由变了但硬件格式没变（插拔耳机、换麦克风数据源）：不重建")
    func sameFormatNoRebuild() {
        supervisor.start()
        timer.advance(by: .seconds(1))
        for _ in 0..<3 {
            supervisor.routeDidChange()
            timer.advance(by: .milliseconds(50))
        }
        timer.advance(by: .seconds(2))
        #expect(host.builds.count == 1)
        #expect(supervisor.rebuilds == 0)
    }

    @Test("建单元本身引出的路由通知不会引起重建，更不会循环")
    func selfInflictedNotificationsDoNotLoop() {
        host.afterBuild = { [supervisor] in supervisor.routeDidChange() }
        supervisor.start()
        timer.advance(by: .seconds(10))
        #expect(host.builds.count == 1)
        #expect(supervisor.rebuilds == 0)
    }

    @Test("硬件格式变了（连上蓝牙 HFP）：合并一串通知后只重建一次")
    func formatChangeRebuildsOnce() {
        supervisor.start()
        timer.advance(by: .seconds(1))
        host.hardwareFormat.sampleRate = 16_000
        supervisor.routeDidChange()
        timer.advance(by: .milliseconds(50))
        supervisor.routeDidChange()
        timer.advance(by: .milliseconds(50))
        supervisor.routeDidChange()
        timer.advance(by: .seconds(2))
        #expect(host.builds == [0, 1_150 * Self.ms])
        #expect(supervisor.rebuilds == 1)
        #expect(host.teardowns == 1)
    }

    @Test("刚建好 500 ms 内格式变了：推迟到这段时间结束再比较，然后重建")
    func formatChangeDuringSettleIsDeferred() {
        supervisor.start()
        timer.advance(by: .milliseconds(100))
        host.hardwareFormat.sampleRate = 24_000
        supervisor.routeDidChange()
        timer.advance(by: .seconds(2))
        #expect(host.builds == [0, 500 * Self.ms])
    }

    @Test("格式来回变：重建限速，间隔 1 秒起翻倍、封顶 8 秒")
    func rebuildsAreRateLimited() {
        supervisor.start()
        timer.advance(by: .seconds(1))
        for i in 0..<150 {
            host.hardwareFormat.sampleRate = i % 2 == 0 ? 16_000 : 48_000
            supervisor.routeDidChange()
            timer.advance(by: .milliseconds(200))
        }
        // 30 秒里不受限的话会重建上百次。
        #expect(supervisor.rebuilds <= 8, "rebuilds \(supervisor.rebuilds)")
        let gaps = zip(host.builds.dropFirst(2), host.builds.dropFirst()).map { ($0 - $1) / Self.ms }
        #expect(gaps.allSatisfy { $0 >= 1_000 }, "gaps \(gaps)")
        #expect(gaps.last.map { $0 >= 8_000 } ?? false, "gaps \(gaps)")
    }

    // MARK: - 媒体服务重置

    @Test("媒体服务重置：格式没变也重建；会话类别还没被 app 设好时不建，等设好后再建")
    func mediaServicesResetWaitsForCategory() {
        supervisor.start()
        timer.advance(by: .seconds(2))
        // 重置后会话回到默认类别。
        host.isSessionReady = false
        supervisor.mediaServicesDidReset()
        timer.advance(by: .milliseconds(250))
        // 200 ms 时检查：旧单元拆掉，类别不对，不建。
        #expect(host.teardowns == 1)
        #expect(host.attempts.count == 1)
        #expect(supervisor.failureStreak == 1)
        #expect(!supervisor.isUnitUp)

        // app 重新设好类别；下一次重试（200 + 250 ms）建好。
        host.isSessionReady = true
        timer.advance(by: .seconds(1))
        #expect(host.builds == [0, 2_450 * Self.ms])
        #expect(supervisor.rebuilds == 1)
        #expect(supervisor.failureStreak == 0)
    }

    @Test("媒体服务重置后 app 重新激活会话（再调 start()）：马上重建，不等退避")
    func mediaServicesResetThenStart() {
        supervisor.start()
        timer.advance(by: .seconds(2))
        host.isSessionReady = false
        supervisor.mediaServicesDidReset()
        timer.advance(by: .milliseconds(210))
        host.isSessionReady = true
        supervisor.start()
        timer.advance(by: .zero)
        #expect(host.builds == [0, 2_210 * Self.ms])
    }
}
