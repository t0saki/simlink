import Foundation
import SimlinkMedia
import Testing
@testable import Simlink

@MainActor
final class FakeRecordingTap: CallRecordingTap {
    var recordingSink: (any RecordingSink)?
}

@MainActor
@Suite("录通话引擎的混音")
struct EngineRecordingCaptureTests {
    let directory = TestDirectory.make()
    let tap = FakeRecordingTap()

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// 一秒 440 Hz 的正弦波（8 kHz）：引擎泵每 20 ms 交给写入端的那种样本。
    private func feedOneSecond(_ sink: any RecordingSink) {
        let samples = (0..<8_000).map { Int16(8_000 * sin(Double($0) * 2 * .pi * 440 / 8_000)) }
        for start in stride(from: 0, to: samples.count, by: 160) {
            samples[start..<start + 160].withUnsafeBufferPointer { sink.append($0) }
        }
    }

    private func end(_ capture: EngineRecordingCapture) async -> Bool {
        await withCheckedContinuation { continuation in
            capture.end { continuation.resume(returning: $0) }
        }
    }

    @Test("开始时挂到引擎上，收尾时摘下；转码成 m4a 写到给定位置，暂存文件删掉")
    func recordsMixedAudio() async throws {
        let capture = EngineRecordingCapture(tap: tap)
        let url = directory.appending(path: "a.recording.m4a")
        try capture.begin(url: url)
        let sink = try #require(tap.recordingSink)
        feedOneSecond(sink)
        capture.pause()
        feedOneSecond(sink)
        try capture.resume()
        feedOneSecond(sink)

        #expect(await end(capture))
        #expect(tap.recordingSink == nil)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: RecordingWriter.spoolURL(for: url).path))
        let size = try #require(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(size > 1_000)
    }

    @Test("一路声音都没收到（mock 的假信令没有音频）：报告没录成，不留文件")
    func nothingRecorded() async throws {
        let capture = EngineRecordingCapture(tap: tap)
        let url = directory.appending(path: "b.recording.m4a")
        try capture.begin(url: url)
        #expect(await end(capture) == false)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: RecordingWriter.spoolURL(for: url).path))
    }

    @Test("没开始就收尾、重复开始：不出错也不覆盖")
    func misuse() async throws {
        let capture = EngineRecordingCapture(tap: tap)
        #expect(await end(capture) == false)
        #expect(throws: (any Error).self) { try capture.resume() }
        try capture.begin(url: directory.appending(path: "c.recording.m4a"))
        #expect(throws: (any Error).self) { try capture.begin(url: directory.appending(path: "d.recording.m4a")) }
        _ = await end(capture)
    }
}
