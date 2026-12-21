import Testing
@testable import SimlinkMedia

@Suite("上行分帧")
struct UplinkFramerTests {
    static let ms: UInt64 = 1_000_000
    let start: UInt64 = 5_000 * UplinkFramerTests.ms

    /// 模拟麦克风按 `micInterval` 送 `micChunk` 个样本、泵每 10 ms 一拍，跑 `duration`。
    private func run(
        framer: inout UplinkFramer,
        ring: SampleRing,
        duration: UInt64,
        micChunk: Int = 80,
        micInterval: UInt64 = 10 * UplinkFramerTests.ms,
        micStarts: UInt64 = 0,
        micStops: UInt64 = .max,
        muted: (UInt64) -> Bool = { _ in false },
        value: Int16 = 4_000,
        from: UInt64 = 0
    ) -> [(UInt64, MicFrame)] {
        var frames: [(UInt64, MicFrame)] = []
        var t = from
        let chunk = [Int16](repeating: value, count: micChunk)
        while t <= duration {
            if t >= micStarts, t < micStops, t % micInterval == 0 {
                chunk.withUnsafeBufferPointer { _ = ring.write($0) }
            }
            if t % (10 * Self.ms) == 0 {
                let now = start + t
                framer.tick(now: now, ring: ring, muted: muted(t)) { frames.append((now, $0)) }
            }
            t += Self.ms
        }
        return frames
    }

    @Test("麦克风正常：每 20 ms 一帧，内容是麦克风样本的 μ-law，seq 从 0 递增")
    func steadyMic() {
        var framer = UplinkFramer()
        let ring = SampleRing(minimumCapacity: 4_096)
        let frames = run(framer: &framer, ring: ring, duration: 2_000 * Self.ms)
        #expect(frames.count >= 99 && frames.count <= 101)
        #expect(frames.map(\.1.sequence) == (0..<UInt32(frames.count)).map { $0 })
        #expect(frames.allSatisfy { $0.1.muLaw.count == 160 })
        let voice = frames.filter { $0.1.kind == .voice }
        #expect(voice.count >= frames.count - 2)
        #expect(voice.allSatisfy { $0.1.muLaw == [UInt8](repeating: MuLaw.encode(4_000), count: 160) })
        // 节奏：第 k 帧最晚在 k × 20 ms 之后 10 ms 内发出，不会超前两帧以上。
        for (i, (time, _)) in frames.enumerated() {
            let elapsed = time - start
            #expect(elapsed + 2 * 20 * Self.ms >= UInt64(i) * 20 * Self.ms)
            #expect(elapsed <= UInt64(i) * 20 * Self.ms + 3 * 20 * Self.ms)
        }
        #expect(ring.availableToRead <= 4 * 160)
    }

    @Test("麦克风断流（重建音频单元）：落后两帧后补静音帧，节奏不断")
    func micStallFillsSilence() {
        var framer = UplinkFramer()
        let ring = SampleRing(minimumCapacity: 4_096)
        let frames = run(
            framer: &framer, ring: ring, duration: 3_000 * Self.ms,
            micStops: 1_000 * Self.ms
        )
        let fillers = frames.filter { $0.1.kind == .filler }
        #expect(fillers.count >= 95 && fillers.count <= 101, "fillers \(fillers.count)")
        #expect(fillers.allSatisfy { $0.1.muLaw.allSatisfy { $0 == MuLaw.silence } })
        #expect(frames.count >= 149 && frames.count <= 151)
        // 断流期间相邻两帧之间不超过 30 ms。
        let stalled = frames.filter { $0.0 >= start + 1_000 * Self.ms }
        for i in 1..<stalled.count {
            #expect(stalled[i].0 - stalled[i - 1].0 <= 30 * Self.ms)
        }
        #expect(framer.stats.fillerFrames == fillers.count)
    }

    @Test("静音：照常每 20 ms 发 0xFF，麦克风样本被读掉不积压")
    func mutedStillEmits() {
        var framer = UplinkFramer()
        let ring = SampleRing(minimumCapacity: 4_096)
        let frames = run(
            framer: &framer, ring: ring, duration: 2_000 * Self.ms,
            muted: { $0 >= 500 * Self.ms && $0 < 1_500 * Self.ms }
        )
        let muted = frames.filter { $0.1.kind == .muted }
        #expect(muted.count >= 49 && muted.count <= 51, "muted \(muted.count)")
        #expect(muted.allSatisfy { $0.1.muLaw == [UInt8](repeating: 0xFF, count: 160) })
        #expect(frames.count >= 99 && frames.count <= 101)
        #expect(ring.availableToRead <= 4 * 160)
        #expect(framer.stats.mutedFrames == muted.count)
        // 静音结束后又是麦克风的声音。
        #expect(frames.last?.1.kind == .voice)
    }

    @Test("麦克风比时钟快：积压有上限，多出来的丢掉")
    func micFasterIsBounded() {
        var framer = UplinkFramer()
        let ring = SampleRing(minimumCapacity: 8_192)
        // 每 10 ms 送 88 个，比 80 多 10%。
        let frames = run(framer: &framer, ring: ring, duration: 5_000 * Self.ms, micChunk: 88)
        #expect(frames.count <= 253)
        #expect(ring.availableToRead <= 4 * 160)
        #expect(framer.stats.discardedMicSamples > 0)
    }

    @Test("泵被耽搁（进程挂起）：不补发一大串，重新对齐节奏")
    func resyncAfterLongPause() {
        var framer = UplinkFramer()
        let ring = SampleRing(minimumCapacity: 4_096)
        var frames: [MicFrame] = []
        framer.tick(now: start, ring: ring, muted: true) { frames.append($0) }
        framer.tick(now: start + 20 * Self.ms, ring: ring, muted: true) { frames.append($0) }
        #expect(frames.count == 2)
        frames.removeAll()
        framer.tick(now: start + 2_000 * Self.ms, ring: ring, muted: true) { frames.append($0) }
        #expect(frames.count == 1)
        #expect(framer.stats.resyncs == 1)
        frames.removeAll()
        framer.tick(now: start + 2_040 * Self.ms, ring: ring, muted: true) { frames.append($0) }
        #expect(frames.count == 2)
    }

    @Test("reset：seq 和统计归零，旧的麦克风样本在第一拍被丢掉")
    func reset() {
        var framer = UplinkFramer()
        let ring = SampleRing(minimumCapacity: 4_096)
        _ = run(framer: &framer, ring: ring, duration: 200 * Self.ms)
        framer.reset()
        #expect(framer.stats == UplinkStats())
        [Int16](repeating: 9_999, count: 320).withUnsafeBufferPointer { _ = ring.write($0) }
        var frames: [MicFrame] = []
        framer.tick(now: start + 10_000 * Self.ms, ring: ring, muted: false) { frames.append($0) }
        #expect(frames.isEmpty)
        #expect(ring.availableToRead == 0)
        [Int16](repeating: 1_234, count: 160).withUnsafeBufferPointer { _ = ring.write($0) }
        framer.tick(now: start + 10_010 * Self.ms, ring: ring, muted: false) { frames.append($0) }
        #expect(frames.first?.sequence == 0)
        #expect(frames.first?.muLaw.first == MuLaw.encode(1_234))
    }
}
