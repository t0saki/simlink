import Foundation
import Synchronization
import Testing
@testable import SimlinkMedia

/// 收集录音混音的假 sink。
final class CollectingSink: RecordingSink {
    private let storage = Mutex<[Int16]>([])

    func append(_ samples: UnsafeBufferPointer<Int16>) {
        storage.withLock { $0.append(contentsOf: samples) }
    }

    var samples: [Int16] { storage.withLock { $0 } }
}

/// 收集上行帧。
final class FrameCollector: Sendable {
    private let storage = Mutex<[MicFrame]>([])

    var handler: @Sendable (MicFrame) -> Void {
        { [self] frame in storage.withLock { $0.append(frame) } }
    }

    var frames: [MicFrame] { storage.withLock { $0 } }
}

@Suite("混音与流水线")
struct PipelineTests {
    @Test("饱和相加：不回绕")
    func saturation() {
        #expect(SampleMixer.saturatingAdd(30_000, 30_000) == .max)
        #expect(SampleMixer.saturatingAdd(-30_000, -30_000) == .min)
        #expect(SampleMixer.saturatingAdd(.max, .min) == -1)
        #expect(SampleMixer.saturatingAdd(1_000, -250) == 750)
        #expect(SampleMixer.saturatingAdd(.min, -1) == .min)

        let a: [Int16] = [100, 32_000, -32_000, 0]
        let b: [Int16] = [-50, 1_000, -1_000, 7]
        var out = [Int16](repeating: 0, count: 4)
        a.withUnsafeBufferPointer { a in
            b.withUnsafeBufferPointer { b in
                out.withUnsafeMutableBufferPointer { SampleMixer.mix(a.baseAddress!, b.baseAddress!, count: 4, into: $0.baseAddress!) }
            }
        }
        #expect(out == [50, 32_767, -32_768, 7])
        a.withUnsafeBufferPointer { a in
            out.withUnsafeMutableBufferPointer { SampleMixer.mix(a.baseAddress!, nil, count: 4, into: $0.baseAddress!) }
        }
        #expect(out == a)
    }

    @Test("渲染的对方声音和麦克风混进录音；静音时麦克风被清零，上行和录音里都没有本机的声音")
    func recordingMix() {
        let pipeline = MediaPipeline()
        pipeline.jitter.startPlayout()
        var buffer = [Int16](repeating: 0, count: 160)
        // 渲染端先接手，再送 3 帧 20000 的对方声音。
        buffer.withUnsafeMutableBufferPointer { pipeline.renderFarEnd(into: $0.baseAddress!, count: 160) }
        pipeline.recording.discardAll()
        pipeline.farEndTap.discardAll()
        for seq in 0..<3 {
            [Int16](repeating: 20_000, count: 160).withUnsafeBufferPointer {
                pipeline.jitter.enqueue(seq: UInt32(seq), samples: $0, arrival: UInt64(seq) * 20_000_000)
            }
        }
        // 一个周期：先渲染再采集，麦克风也是 20000。
        buffer.withUnsafeMutableBufferPointer { pipeline.renderFarEnd(into: $0.baseAddress!, count: 160) }
        #expect(buffer[100] == 20_000)
        var mic = [Int16](repeating: 20_000, count: 160)
        mic.withUnsafeMutableBufferPointer { pipeline.captureMic($0.baseAddress!, count: 160) }

        let sink = CollectingSink()
        var frames: [MicFrame] = []
        pipeline.pumpTick(now: 1_000_000_000, emit: { frames.append($0) })
        pipeline.drainRecording(sink: sink)
        #expect(sink.samples.count == 160)
        #expect(sink.samples[100] == .max, "20000 + 20000 饱和到 32767")
        #expect(sink.samples[0] < .max, "开头还在淡入")

        // 静音：麦克风被清零，录音里只剩对方。
        pipeline.muted.store(true, ordering: .relaxed)
        buffer.withUnsafeMutableBufferPointer { pipeline.renderFarEnd(into: $0.baseAddress!, count: 160) }
        mic = [Int16](repeating: 20_000, count: 160)
        mic.withUnsafeMutableBufferPointer { pipeline.captureMic($0.baseAddress!, count: 160) }
        #expect(mic.allSatisfy { $0 == 0 })
        pipeline.pumpTick(now: 1_020_000_000, emit: { frames.append($0) })
        pipeline.drainRecording(sink: sink)
        #expect(sink.samples.count == 320)
        #expect(sink.samples[160 + 100] == 20_000)
        #expect(frames.allSatisfy { $0.kind != .voice || $0.muLaw.allSatisfy { $0 == MuLaw.silence } })
    }

    @Test("对方声音的分支积压有上限：输入回调长期少取也不会越积越多")
    func tapBacklogBounded() {
        let pipeline = MediaPipeline()
        var buffer = [Int16](repeating: 0, count: 512)
        var mic = [Int16](repeating: 0, count: 64)
        for _ in 0..<100 {
            buffer.withUnsafeMutableBufferPointer { pipeline.renderFarEnd(into: $0.baseAddress!, count: 512) }
            mic.withUnsafeMutableBufferPointer { pipeline.captureMic($0.baseAddress!, count: 64) }
        }
        #expect(pipeline.farEndTap.availableToRead <= 960)
    }
}

@Suite("回环引擎")
struct LoopbackEngineTests {
    static let ms: UInt64 = 1_000_000

    /// 送 `count` 帧对方声音（440 Hz 正弦），每 20 ms 一帧；引擎每 10 ms 推进一拍。
    private func drive(_ engine: LoopbackVoiceEngine, clock: ManualMediaClock, frames count: Int, firstSeq: Int = 0) {
        for i in 0..<(count * 2) {
            if i % 2 == 0 {
                let seq = firstSeq + i / 2
                let pcm = (0..<160).map { Int16(8_000 * sin(Double(seq * 160 + $0) * 2 * .pi * 440 / 8_000)) }
                engine.enqueueFarEnd(seq: UInt32(seq), muLaw: MuLaw.encode(pcm))
            }
            clock.advance(by: .milliseconds(10))
            engine.tick()
        }
    }

    @Test("回声模式：上行帧按节奏发出，内容是对方的声音；录音收到的样本数跟上时间")
    func echo() throws {
        let clock = ManualMediaClock()
        let engine = LoopbackVoiceEngine(microphone: .echo, clock: clock, runsTimer: false)
        let collector = FrameCollector()
        let sink = CollectingSink()
        engine.onMicFrame = collector.handler
        engine.recordingSink = sink
        try engine.start()
        #expect(engine.isRunning)
        drive(engine, clock: clock, frames: 100)

        let frames = collector.frames
        #expect(frames.count >= 98 && frames.count <= 102, "frames \(frames.count)")
        #expect(frames.map(\.sequence) == (0..<UInt32(frames.count)).map { $0 })
        let loud = frames.filter { frame in frame.muLaw.contains { abs(Int(MuLaw.decode($0))) > 4_000 } }
        #expect(loud.count >= 80, "有声的帧 \(loud.count)")
        // 2 秒 = 16000 个样本，最多差一拍。
        #expect(abs(sink.samples.count - 16_000) <= 80)
        let stats = engine.stats
        #expect(stats.playout.receivedFrames == 100)
        #expect(stats.playout.underruns == 0)
        #expect(stats.uplink.framesSent == frames.count)
    }

    @Test("静音：照常发帧，全是 0xFF；取消静音后恢复")
    func mute() throws {
        let clock = ManualMediaClock()
        let engine = LoopbackVoiceEngine(microphone: .echo, clock: clock, runsTimer: false)
        let collector = FrameCollector()
        engine.onMicFrame = collector.handler
        try engine.start()
        engine.isMuted = true
        #expect(engine.isMuted)
        drive(engine, clock: clock, frames: 50)
        let muted = collector.frames
        #expect(muted.count >= 49)
        #expect(muted.allSatisfy { $0.kind == .muted && $0.muLaw.allSatisfy { $0 == 0xFF } })

        engine.isMuted = false
        drive(engine, clock: clock, frames: 50, firstSeq: 50)
        #expect(collector.frames.dropFirst(muted.count + 5).contains { $0.kind == .voice })
    }

    @Test("stop：清零统计和 seq；下一通从干净的状态开始；没运行时 tick 不发帧")
    func stopResets() throws {
        let clock = ManualMediaClock()
        let engine = LoopbackVoiceEngine(microphone: .silence, clock: clock, runsTimer: false)
        let collector = FrameCollector()
        engine.onMicFrame = collector.handler
        try engine.start()
        try engine.start()
        drive(engine, clock: clock, frames: 20)
        #expect(collector.frames.count >= 19)
        engine.stop()
        #expect(!engine.isRunning)
        #expect(engine.stats == VoiceEngineStats(playout: JitterBufferStats(targetDelay: .milliseconds(40))))

        let before = collector.frames.count
        clock.advance(by: .milliseconds(200))
        engine.tick()
        #expect(collector.frames.count == before)

        try engine.start()
        drive(engine, clock: clock, frames: 5)
        #expect(collector.frames[before].sequence == 0)
        #expect(collector.frames.dropFirst(before).allSatisfy { $0.muLaw.allSatisfy { $0 == MuLaw.silence } })
        engine.stop()
    }

    @Test("录音落盘卡住（write / fsync 阻塞）时上行照常按 20 ms 发帧")
    func slowRecordingDoesNotStallUplink() async throws {
        let engine = LoopbackVoiceEngine(microphone: .silence)
        let collector = FrameCollector()
        let sink = BlockingSink()
        engine.onMicFrame = collector.handler
        engine.recordingSink = sink
        try engine.start()
        // 等录音第一次落盘并卡住。
        for _ in 0..<200 where !sink.isBlocked {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sink.isBlocked)
        let before = collector.frames.count
        try await Task.sleep(for: .milliseconds(400))
        let during = collector.frames.count - before
        sink.release()
        engine.stop()
        // 400 ms 约 20 帧；录音和泵在同一条队列上时这里是 0。
        #expect(during >= 10, "录音卡住期间发出的上行帧 \(during)")
        #expect(sink.appended > 0)
    }

    @Test("定时器驱动：真实时钟下也按 20 ms 节奏发帧")
    func timerDriven() async throws {
        let engine = LoopbackVoiceEngine(microphone: .silence)
        let collector = FrameCollector()
        engine.onMicFrame = collector.handler
        try engine.start()
        try await Task.sleep(for: .milliseconds(500))
        engine.stop()
        let count = collector.frames.count
        // 500 ms 约 25 帧；CI 机器上定时器可能被耽搁，放宽下限。
        #expect(count >= 15 && count <= 30, "frames \(count)")
    }
}

/// 第一次 `append` 时卡住，直到 `release()`：模拟存储繁忙时 `fsync` 卡住。
final class BlockingSink: RecordingSink, Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let state = Mutex<(blocked: Bool, released: Bool, appended: Int)>((false, false, 0))

    func append(_ samples: UnsafeBufferPointer<Int16>) {
        let shouldBlock = state.withLock { state in
            state.appended += samples.count
            guard !state.released, !state.blocked else { return false }
            state.blocked = true
            return true
        }
        if shouldBlock { gate.wait() }
    }

    var isBlocked: Bool { state.withLock { $0.blocked && !$0.released } }
    var appended: Int { state.withLock { $0.appended } }

    func release() {
        state.withLock { $0.released = true }
        gate.signal()
    }
}
