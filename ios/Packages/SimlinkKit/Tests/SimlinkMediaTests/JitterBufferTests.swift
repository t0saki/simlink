import Foundation
import Testing
@testable import SimlinkMedia

/// 确定性的离线模拟：按时间顺序交替"网络到达"和"渲染回调取数"，全在一个线程上，时间是模拟的。
struct PlayoutSimulation {
    static let ms: UInt64 = 1_000_000

    let jitter: JitterBuffer
    /// 渲染回调每次取多少样本（循环使用），总速率严格是 8 kHz。
    var renderPattern: [Int] = [80, 37, 123, 80, 160, 40, 120, 0].filter { $0 > 0 }
    /// 第 seq 帧的到达时刻（纳秒）。
    var arrival: (Int) -> UInt64
    /// 第 seq 帧的内容。
    var frame: (Int) -> [Int16] = PlayoutSimulation.speechLike

    private(set) var output: [Int16] = []
    /// (模拟时刻, 当前缓冲时延 ms)
    private(set) var delays: [(time: UInt64, delay: Double)] = []
    var keepsOutput = false

    private var nextSeq = 0
    private var rendered = 0
    private var patternIndex = 0
    private var scratch = [Int16](repeating: 0, count: 4_096)

    init(jitter: JitterBuffer = JitterBuffer(), arrival: @escaping (Int) -> UInt64) {
        self.jitter = jitter
        self.arrival = arrival
    }

    /// 播放从 `start` 开始（之前是预缓冲阶段）。
    mutating func run(until end: UInt64, playoutStart start: UInt64 = 0) {
        var started = false
        while true {
            let renderSize = renderPattern[patternIndex % renderPattern.count]
            // 渲染第 k 批在"取完这批之后正好播放到的时刻"发生：取数速率严格 8 kHz。
            let renderTime = start + UInt64(rendered + renderSize) * 1_000_000_000 / 8_000
            let arrivalTime = arrival(nextSeq)
            let now = min(renderTime, arrivalTime)
            guard now <= end else { break }
            if !started, now >= start {
                jitter.startPlayout()
                started = true
            }
            if arrivalTime <= renderTime {
                let samples = frame(nextSeq)
                samples.withUnsafeBufferPointer {
                    jitter.enqueue(seq: UInt32(truncatingIfNeeded: nextSeq), samples: $0, arrival: arrivalTime)
                }
                nextSeq += 1
            } else {
                scratch.withUnsafeMutableBufferPointer { jitter.render(into: $0.baseAddress!, count: renderSize) }
                if keepsOutput { output.append(contentsOf: scratch[0..<renderSize]) }
                rendered += renderSize
                patternIndex += 1
                if patternIndex % 8 == 0 {
                    delays.append((renderTime, Self.milliseconds(jitter.stats.currentDelay)))
                }
            }
        }
    }

    func maxDelay(after time: UInt64) -> Double {
        delays.filter { $0.time >= time }.map(\.delay).max() ?? 0
    }

    func meanDelay(after time: UInt64) -> Double {
        let values = delays.filter { $0.time >= time }.map(\.delay)
        return values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    static func milliseconds(_ d: Duration) -> Double {
        Double(d.nanoseconds) / 1e6
    }

    /// 像说话一样：1.2 秒有声（正弦，幅度 3000），0.6 秒停顿（很小的底噪）。
    static func speechLike(_ seq: Int) -> [Int16] {
        let inSpurt = (seq % 90) < 60
        return (0..<160).map { i in
            let n = seq * 160 + i
            if inSpurt {
                return Int16(3000 * sin(Double(n) * 2 * .pi * 440 / 8000))
            }
            return Int16((n * 7919) % 31) - 15
        }
    }

    /// 每帧一个常数值，便于认出播放出来的是哪一帧。
    static func marked(_ seq: Int) -> [Int16] {
        Array(repeating: Int16(1000 + seq * 10), count: 160)
    }
}

@Suite("抖动缓冲")
struct JitterBufferTests {
    let ms = PlayoutSimulation.ms

    @Test("稳定到达（带几毫秒抖动）：不欠载，时延贴着 40 ms 的下限")
    func steady() {
        var rng = SplitMix(seed: 7)
        let offsets = (0..<2_000).map { _ in UInt64(rng.unit() * 8) * PlayoutSimulation.ms }
        var sim = PlayoutSimulation { seq in UInt64(seq) * 20 * PlayoutSimulation.ms + offsets[seq % offsets.count] }
        sim.run(until: 30_000 * ms)
        let stats = sim.jitter.stats
        #expect(stats.underruns == 0)
        #expect(stats.droppedFrames == 0)
        #expect(stats.receivedFrames >= 1_495)
        let target = PlayoutSimulation.milliseconds(stats.targetDelay)
        #expect(target >= 40 && target <= 60, "target \(target)")
        #expect(sim.maxDelay(after: 2_000 * ms) <= 100)
    }

    @Test("卡顿 500 ms 后突发到达：欠载一次，之后丢帧（优先低能量）追回到目标附近")
    func burstAfterStall() {
        let stallStart: UInt64 = 2_000 * PlayoutSimulation.ms
        let stallEnd: UInt64 = 2_500 * PlayoutSimulation.ms
        var sim = PlayoutSimulation { seq in
            let t = UInt64(seq) * 20 * PlayoutSimulation.ms
            return (t >= stallStart && t < stallEnd) ? stallEnd : t
        }
        sim.run(until: 25_000 * ms)
        let stats = sim.jitter.stats
        #expect(stats.underruns == 1)
        #expect(stats.droppedFrames >= 10, "dropped \(stats.droppedFrames)")
        #expect(stats.lowEnergyDrops * 2 >= stats.droppedFrames, "low \(stats.lowEnergyDrops) of \(stats.droppedFrames)")
        // 卡顿刚结束时积压约 500 ms。
        #expect(sim.maxDelay(after: stallEnd) >= 400)
        // 几秒后回到目标附近，并且抖动估计慢慢回落，目标也降回下限附近。
        #expect(sim.maxDelay(after: 8_000 * ms) <= 200 + 40 + 20)
        #expect(sim.maxDelay(after: 20_000 * ms) <= 120)
        #expect(PlayoutSimulation.milliseconds(stats.targetDelay) <= 60)
    }

    @Test("发送端快 0.1%，10 分钟：时延有界，靠丢帧追回")
    func senderFast() {
        var sim = PlayoutSimulation { seq in UInt64(Double(seq) * 19.98 * 1e6) }
        sim.run(until: 600_000 * ms)
        let stats = sim.jitter.stats
        // 10 分钟多到 600 ms 的音频，约 30 帧。
        #expect(stats.droppedFrames >= 25 && stats.droppedFrames <= 45, "dropped \(stats.droppedFrames)")
        #expect(stats.underruns <= 1)
        #expect(sim.maxDelay(after: 5_000 * ms) <= 200)
        #expect(sim.meanDelay(after: 300_000 * ms) <= 120)
    }

    @Test("发送端慢 0.1%，10 分钟：时延有界，偶尔欠载后重新缓冲")
    func senderSlow() {
        var sim = PlayoutSimulation { seq in UInt64(Double(seq) * 20.02 * 1e6) }
        sim.run(until: 600_000 * ms)
        let stats = sim.jitter.stats
        #expect(stats.droppedFrames == 0)
        // 每分钟少 60 ms 的音频；每次欠载重新攒 40 ms，最多十几次。
        #expect(stats.underruns <= 20, "underruns \(stats.underruns)")
        #expect(sim.maxDelay(after: 5_000 * ms) <= 120)
    }

    @Test("播放开始前只留最近 200 ms；开始后从那里接着播")
    func prePlayoutKeepsRecent() {
        let jitter = JitterBuffer()
        for seq in 0..<100 {
            PlayoutSimulation.marked(seq).withUnsafeBufferPointer {
                jitter.enqueue(seq: UInt32(seq), samples: $0, arrival: UInt64(seq) * 20 * ms)
            }
        }
        #expect(PlayoutSimulation.milliseconds(jitter.stats.currentDelay) == 200)
        #expect(!jitter.isPlaying)

        jitter.startPlayout()
        var out = [Int16](repeating: -1, count: 160)
        // 第一次取数时渲染端接手；预缓冲要等下一帧到达时才放进来，这次是静音。
        out.withUnsafeMutableBufferPointer { jitter.render(into: $0.baseAddress!, count: 160) }
        #expect(out.allSatisfy { $0 == 0 })
        #expect(jitter.isPlaying)
        PlayoutSimulation.marked(100).withUnsafeBufferPointer {
            jitter.enqueue(seq: 100, samples: $0, arrival: 100 * 20 * ms)
        }
        var played: [Int16] = []
        for _ in 0..<11 {
            out.withUnsafeMutableBufferPointer { jitter.render(into: $0.baseAddress!, count: 160) }
            played += out
        }
        // 淡入之后，第一帧是 seq 90（1900），最后是 seq 100（2000）；更早的都被丢了。
        #expect(played[100] == 1900)
        #expect(played[160 * 10 + 50] == 2000)
        #expect(!played.contains(1890))
        #expect(jitter.stats.underruns == 0)
    }

    @Test("欠载时淡出、恢复时淡入：输出没有突变")
    func fadesAroundUnderrun() {
        let jitter = JitterBuffer()
        var sim = PlayoutSimulation(jitter: jitter) { seq in
            // 1 秒后断 300 ms
            let t = UInt64(seq) * 20 * PlayoutSimulation.ms
            return t < 1_000 * PlayoutSimulation.ms ? t : t + 300 * PlayoutSimulation.ms
        }
        sim.frame = { _ in Array(repeating: 12_000, count: 160) }
        sim.keepsOutput = true
        sim.run(until: 3_000 * ms)
        #expect(jitter.stats.underruns == 1)
        let output = sim.output
        var maxStep = 0
        for i in 1..<output.count { maxStep = max(maxStep, abs(Int(output[i]) - Int(output[i - 1]))) }
        // 40 个样本的线性淡入淡出：每步约 12000 / 40 = 300。
        #expect(maxStep <= 320, "max step \(maxStep)")
        #expect(output.contains(0))
        #expect(output.last == 12_000)
    }

    @Test("卡顿超过硬上限：直接跳到目标水位，不慢慢追")
    func hardLimitSkips() {
        var sim = PlayoutSimulation { seq in
            let t = UInt64(seq) * 20 * PlayoutSimulation.ms
            return (t >= 1_000 * PlayoutSimulation.ms && t < 4_000 * PlayoutSimulation.ms) ? 4_000 * PlayoutSimulation.ms : t
        }
        sim.run(until: 10_000 * ms)
        let stats = sim.jitter.stats
        #expect(stats.droppedFrames >= 100, "dropped \(stats.droppedFrames)")
        // 突发本身一下子到了 3 秒；跳过之后积压不超过硬上限，再由正常的追延迟收回到目标附近。
        #expect(sim.maxDelay(after: 4_000 * ms) <= 1_000)
        #expect(sim.maxDelay(after: 8_000 * ms) <= 260)
    }

    @Test("停止再开始：上一段剩下的声音被丢掉；reset 清零统计和 seq 状态")
    func restartDiscardsStale() {
        let jitter = JitterBuffer()
        jitter.startPlayout()
        var out = [Int16](repeating: 0, count: 160)
        out.withUnsafeMutableBufferPointer { jitter.render(into: $0.baseAddress!, count: 160) }
        for seq in 0..<10 {
            Array(repeating: Int16(5_000), count: 160).withUnsafeBufferPointer {
                jitter.enqueue(seq: UInt32(seq), samples: $0, arrival: UInt64(seq) * 20 * ms)
            }
        }
        #expect(PlayoutSimulation.milliseconds(jitter.stats.currentDelay) == 200)
        jitter.reset()
        #expect(jitter.stats == JitterBufferStats(targetDelay: .milliseconds(40)))

        // 新的一通：seq 从 0 重新开始，不算缺帧。
        for seq in 0..<3 {
            Array(repeating: Int16(-7_000), count: 160).withUnsafeBufferPointer {
                jitter.enqueue(seq: UInt32(seq), samples: $0, arrival: 10_000 * ms + UInt64(seq) * 20 * ms)
            }
        }
        jitter.startPlayout()
        out.withUnsafeMutableBufferPointer { jitter.render(into: $0.baseAddress!, count: 160) }
        Array(repeating: Int16(-7_000), count: 160).withUnsafeBufferPointer {
            jitter.enqueue(seq: 3, samples: $0, arrival: 10_060 * ms)
        }
        var played: [Int16] = []
        for _ in 0..<4 {
            out.withUnsafeMutableBufferPointer { jitter.render(into: $0.baseAddress!, count: 160) }
            played += out
        }
        #expect(!played.contains(5_000))
        #expect(played.contains(-7_000))
        #expect(jitter.stats.lostFrames == 0)
    }

    @Test("seq 空洞计入上游缺帧；μ-law 入口解码后入队")
    func lostFramesAndMuLaw() {
        let jitter = JitterBuffer()
        let frame = [UInt8](repeating: MuLaw.encode(8_000), count: 160)
        for (i, seq) in [0, 1, 2, 5, 6, 10].enumerated() {
            frame.withUnsafeBytes { jitter.enqueue(seq: UInt32(seq), muLaw: $0, arrival: UInt64(i) * 20 * ms) }
        }
        let stats = jitter.stats
        #expect(stats.lostFrames == 5)
        #expect(stats.receivedFrames == 6)
        #expect(PlayoutSimulation.milliseconds(stats.currentDelay) == 120)
        // 空帧不处理。
        [UInt8]().withUnsafeBytes { jitter.enqueue(seq: 11, muLaw: $0, arrival: 200 * ms) }
        #expect(jitter.stats.receivedFrames == 6)
    }

    @Test("到达抖动估计：抖动越大目标越高，封顶 200 ms")
    func adaptiveTarget() {
        // 每 100 ms 的 5 帧攒在一起到：每组第一帧晚到 80 ms。
        var sim = PlayoutSimulation { seq in
            UInt64(seq / 5) * 100 * PlayoutSimulation.ms + 80 * PlayoutSimulation.ms
        }
        sim.run(until: 10_000 * ms)
        let target = PlayoutSimulation.milliseconds(sim.jitter.stats.targetDelay)
        #expect(target >= 100 && target <= 140, "target \(target)")
        #expect(sim.jitter.stats.underruns <= 1)

        var wild = PlayoutSimulation { seq in
            // 每 2 秒卡 400 ms
            let t = UInt64(seq) * 20 * PlayoutSimulation.ms
            let phase = t % (2_000 * PlayoutSimulation.ms)
            return phase < 400 * PlayoutSimulation.ms ? t - phase + 400 * PlayoutSimulation.ms : t
        }
        wild.run(until: 10_000 * ms)
        // 最后一次卡顿在 8.0–8.4 秒，之后目标从 200 ms 慢慢回落。
        let wildTarget = PlayoutSimulation.milliseconds(wild.jitter.stats.targetDelay)
        #expect(wildTarget >= 150 && wildTarget <= 200, "target \(wildTarget)")
    }

    @Test("断线接回：新连接的 seq 按 downlinkBase 接着编，抖动估计重取基线，目标水位几帧内回到 40 ms，不记缺帧")
    func reconnectRestartsJitterBaseline() {
        let jitter = JitterBuffer()
        let frame = [Int16](repeating: 1_000, count: 160)
        func send(_ seq: UInt32, at time: UInt64) {
            frame.withUnsafeBufferPointer { jitter.enqueue(seq: seq, samples: $0, arrival: time) }
        }
        // 旧连接：匀速到达 600 帧（12 秒）。
        for i in 0..<600 { send(UInt32(i), at: UInt64(i) * 20 * ms) }
        #expect(PlayoutSimulation.milliseconds(jitter.stats.targetDelay) == 40)

        // 断线 2 秒后接回：新连接上的 seq 从 0 起，映射到引擎的 seq 用 downlinkBase。
        let base = JitterBuffer.downlinkBase(continuingAfter: 599)
        let resume = 600 * 20 * ms + 2_000 * ms
        for i in 0..<10 { send(base &+ UInt32(i), at: resume + UInt64(i) * 20 * ms) }
        let target = PlayoutSimulation.milliseconds(jitter.stats.targetDelay)
        #expect(target <= 60, "接回后目标水位 \(target) ms")
        #expect(jitter.stats.lostFrames == 0, "接回时跳过的 seq 不算缺帧")
        #expect(jitter.stats.receivedFrames == 610)

        // 对照：要是接着上一帧 +1 编，断线时长会被当成抖动，目标水位被钉在上限。
        let naive = JitterBuffer()
        for i in 0..<600 {
            frame.withUnsafeBufferPointer { naive.enqueue(seq: UInt32(i), samples: $0, arrival: UInt64(i) * 20 * ms) }
        }
        for i in 0..<10 {
            frame.withUnsafeBufferPointer {
                naive.enqueue(seq: UInt32(600 + i), samples: $0, arrival: resume + UInt64(i) * 20 * ms)
            }
        }
        #expect(PlayoutSimulation.milliseconds(naive.stats.targetDelay) == 200)
        #expect(JitterBuffer.downlinkBase(continuingAfter: nil) == 0)
        #expect(JitterBuffer.downlinkBase(continuingAfter: .max) == JitterBuffer.timelineBreakJump &- 1, "seq 回绕")
    }
}
