import AVFoundation
import Foundation
import Testing
@testable import SimlinkMedia

@Suite("录音写入")
struct RecordingWriterTests {
    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SimlinkMediaTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func tone(seconds: Double, amplitude: Double = 8_000, frequency: Double = 440, offset: Int = 0) -> [Int16] {
        (0..<Int(seconds * 8_000)).map { Int16(amplitude * sin(Double(offset + $0) * 2 * .pi * frequency / 8_000)) }
    }

    private func append(_ writer: RecordingWriter, _ samples: [Int16]) {
        // 模拟泵：每次交 160 个样本。
        for start in stride(from: 0, to: samples.count, by: 160) {
            samples[start..<min(start + 160, samples.count)].withUnsafeBufferPointer { writer.append($0) }
        }
    }

    @Test("开始、暂停、继续、收尾：产出可读的单声道 AAC，暂停期间的样本不进文件，暂存文件被删掉")
    func pauseResumeProducesReadableFile() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("0f1e2d3c-0000-4000-8000-000000000001.recording.m4a")
        let spool = RecordingWriter.spoolURL(for: destination)
        #expect(spool.lastPathComponent == "0f1e2d3c-0000-4000-8000-000000000001.recording.caf")

        let writer = RecordingWriter()
        try writer.begin(url: destination)
        #expect(writer.isRecording)
        #expect(FileManager.default.fileExists(atPath: spool.path))
        append(writer, tone(seconds: 1))
        writer.pause()
        #expect(!writer.isRecording)
        append(writer, tone(seconds: 0.5, amplitude: 30_000))
        try writer.resume()
        append(writer, tone(seconds: 1, offset: 8_000))
        #expect(writer.recordedDuration == .seconds(2))
        try writer.end()
        #expect(!writer.isRecording)
        #expect(!FileManager.default.fileExists(atPath: spool.path))

        let file = try AVAudioFile(forReading: destination)
        #expect(file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.fileFormat.sampleRate == 8_000)
        // AAC 有编码延迟和按 1024 帧对齐的尾巴；时长应在 2 秒上下一个包之内。
        #expect(abs(Int(file.length) - 16_000) <= 2_048, "length \(file.length)")

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        let peak = samples.map(abs).max() ?? 0
        // 原信号峰值 8000 / 32768 ≈ 0.244；暂停期间的 30000（0.92）没有写进去。
        #expect(peak > 0.18 && peak < 0.35, "peak \(peak)")
    }

    @Test("进程被杀（没有收尾）：暂存的 CAF 随时可读，样本一个不差；之后可以补救成 m4a")
    func crashLeavesReadableSpool() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("call.recording.m4a")
        let spool = RecordingWriter.spoolURL(for: destination)

        let writer = RecordingWriter()
        try writer.begin(url: destination)
        let ramp: [Int16] = (0..<4_000).map { Int16($0 * 8 - 16_000) }
        append(writer, ramp)

        // 写入端还活着、从没收尾（相当于进程在这一刻被杀）：直接读暂存文件。
        let snapshot = directory.appendingPathComponent("snapshot.caf")
        try FileManager.default.copyItem(at: spool, to: snapshot)
        // 再模拟一次写到一半：末尾多出半个样本。
        let handle = try FileHandle(forWritingTo: snapshot)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x12]))
        try handle.close()

        let file = try AVAudioFile(forReading: snapshot, commonFormat: .pcmFormatInt16, interleaved: true)
        #expect(file.fileFormat.sampleRate == 8_000)
        #expect(file.length == 4_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_000))
        try file.read(into: buffer)
        let read = Array(UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength)))
        #expect(read == ramp)

        let recovered = directory.appendingPathComponent("recovered.m4a")
        try RecordingWriter.recover(spool: snapshot, to: recovered)
        #expect(!FileManager.default.fileExists(atPath: snapshot.path))
        let aac = try AVAudioFile(forReading: recovered)
        #expect(abs(Int(aac.length) - 4_000) <= 2_048)
        try writer.end()
    }

    @Test("误用：重复开始报错，没开始就继续报错，没开始就收尾是空操作；空录音也能收尾")
    func misuse() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = RecordingWriter()
        #expect(throws: RecordingWriter.WriterError.notRecording) { try writer.resume() }
        try writer.end()
        let destination = directory.appendingPathComponent("empty.m4a")
        try writer.begin(url: destination)
        #expect(throws: RecordingWriter.WriterError.alreadyRecording) { try writer.begin(url: destination) }
        try writer.end()
        #expect(FileManager.default.fileExists(atPath: destination.path))
        let missing = directory.appendingPathComponent("no-such-dir/x.m4a")
        #expect(throws: RecordingWriter.WriterError.self) { try writer.begin(url: missing) }
    }

    @Test("收尾转码一通 10 分钟的电话：在可接受的时间内完成")
    func longCallEncodeTime() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("long.m4a")
        let writer = RecordingWriter()
        try writer.begin(url: destination)
        let chunk = tone(seconds: 1)
        for _ in 0..<600 { chunk.withUnsafeBufferPointer { writer.append($0) } }
        let clock = ContinuousClock()
        let elapsed = try clock.measure { try writer.end() }
        let file = try AVAudioFile(forReading: destination)
        #expect(abs(Int(file.length) - 4_800_000) <= 2_048)
        let size = try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int ?? 0
        // 24 kbps × 600 s ≈ 1.8 MB。
        #expect(size > 1_000_000 && size < 2_500_000, "size \(size)")
        #expect(elapsed < .seconds(10), "encode \(elapsed)")
        print("10 分钟录音收尾转码耗时 \(elapsed)，文件 \(size) 字节")
    }
}
