/// 估计到达抖动：帧按 seq 本应匀速到达，实际到达时间比"最早的那帧"晚了多少。
///
/// 每帧算相对时延 `r = 到达时刻 − seq × 帧长`。发送端时钟和本机时钟有固定偏差、两端时钟有漂移，
/// 所以 `r` 的绝对值没有意义；取最近 `window` 帧里 `r` 的最小值当基线，`r − 基线` 就是这帧晚到了多少（"扩散"）。
/// 基线是滑动窗口最小值（单调队列，O(1) 均摊），时钟漂移时基线跟着走，不会越积越大。
///
/// 抖动估计取扩散的"峰值保持 + 慢回落"：晚到的帧一出现立刻把估计抬上去（下一次卡顿大概率同样严重），
/// 之后每帧按 `decay` 的比例向当前扩散回落（默认约 4 秒的时间常数）。峰值先封顶到 `peakCap`，
/// 一次 500 ms 的卡顿不会让缓冲在之后十几秒里都按 500 ms 去攒。
///
/// 只在网络线程上用（抖动缓冲的生产者一侧），不是实时代码；存储在初始化时一次分配好。
struct ArrivalJitterEstimator {
    let frameNanos: Int64
    let window: Int
    let peakCap: Double
    let decay: Double
    /// seq 跳变超过这么多帧（或倒退）就当作时间线断了，基线重来。
    let maximumGap: Int64
    static let defaultMaximumGap: Int64 = 3_000

    private(set) var lastSeq: UInt32?
    /// 把 32 位 seq 展开成单调的帧序号。
    private var index: Int64 = 0
    private var dequeIndex: [Int64]
    private var dequeValue: [Int64]
    private var head = 0
    private var count = 0
    /// 当前抖动估计（纳秒）。
    private(set) var peak: Double = 0

    init(frameNanos: Int64, window: Int, peakCap: Double, decayFrames: Double, maximumGap: Int64 = defaultMaximumGap) {
        precondition(window > 0 && decayFrames >= 1)
        self.frameNanos = frameNanos
        self.window = window
        self.peakCap = peakCap
        self.decay = 1 / decayFrames
        self.maximumGap = maximumGap
        dequeIndex = Array(repeating: 0, count: window)
        dequeValue = Array(repeating: 0, count: window)
    }

    /// 记一帧到达。返回这帧之前上游缺了几帧（seq 的空洞）。
    mutating func observe(seq: UInt32, arrival: UInt64) -> Int {
        var lost = 0
        if let last = lastSeq {
            let diff = Int64(Int32(bitPattern: seq &- last))
            if diff >= 1 && diff <= maximumGap {
                index += diff
                lost = Int(diff - 1)
            } else {
                // 重复、倒退或跳得太远（断线接回：`JitterBuffer.downlinkBase(continuingAfter:)` 故意跳一大段）：旧基线不再可比。
                // 跳过的这段不算缺帧。
                index += 1
                count = 0
            }
        }
        lastSeq = seq
        let relative = Int64(truncatingIfNeeded: arrival) &- index &* frameNanos
        push(index: index, value: relative)
        let spread = min(Double(relative &- minimum), peakCap)
        if spread >= peak {
            peak = spread
        } else {
            peak -= (peak - spread) * decay
        }
        return lost
    }

    mutating func reset() {
        lastSeq = nil
        index = 0
        count = 0
        peak = 0
    }

    private var minimum: Int64 { dequeValue[head] }

    /// 单调队列：从队尾挤掉不小于新值的，从队头挤掉出了窗口的。队列里的 index 严格递增且都在窗口内，最多 `window` 个。
    private mutating func push(index: Int64, value: Int64) {
        while count > 0 {
            let tail = (head + count - 1) % window
            guard dequeValue[tail] >= value else { break }
            count -= 1
        }
        while count > 0, dequeIndex[head] <= index - Int64(window) {
            head = (head + 1) % window
            count -= 1
        }
        if count == window {
            // 只有 index 不递增时才会满；observe 保证递增，这里只是防御。
            head = (head + 1) % window
            count -= 1
        }
        let slot = (head + count) % window
        dequeIndex[slot] = index
        dequeValue[slot] = value
        count += 1
    }
}
