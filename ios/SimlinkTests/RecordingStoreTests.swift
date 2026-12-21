import Foundation
import SimlinkCore
import SimlinkMedia
import Testing
@testable import Simlink

@MainActor
@Suite("录音文件")
struct RecordingStoreTests {
    let directory = TestDirectory.make()
    let a = "c26eaee3-2404-4c2c-be39-a44bc0f511a8"
    let b = "0f6c1d2e-0000-4000-8000-000000000001"

    init() {
        // 摘要按中文原文断言：固定成简体中文，不受跑测试的模拟器语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    private func write(_ store: RecordingStore, _ callID: String, bytes: Int) throws {
        let url = try store.destination(for: callID)
        try Data(repeating: 1, count: bytes).write(to: url)
        store.commit(callID)
    }

    @Test("列出已有录音、条数和总大小；目录不存在时为空")
    func listing() throws {
        let store = RecordingStore(directory: directory)
        #expect(store.count == 0)
        #expect(store.totalBytes == 0)

        try write(store, a, bytes: 300)
        try write(store, b, bytes: 200)
        // 不相干的文件不算。
        try Data().write(to: directory.appending(path: "notes.txt"))
        store.reload()
        #expect(store.callIDs == [a, b])
        #expect(store.count == 2)
        #expect(store.totalBytes == 500)
        #expect(store.contains(a.uppercased()), "按小写比较")
        #expect(store.url(for: a)?.lastPathComponent == "\(a).m4a")
        #expect(store.url(for: "ffffffff-0000-4000-8000-000000000000") == nil)

        // 换一个实例（重新打开 app）也能读出来。
        #expect(RecordingStore(directory: directory).callIDs == [a, b])
    }

    @Test("删除单条、全部删除")
    func deleting() throws {
        let store = RecordingStore(directory: directory)
        try write(store, a, bytes: 300)
        try write(store, b, bytes: 200)
        store.reload()

        store.delete(a)
        #expect(store.callIDs == [b])
        #expect(store.totalBytes == 200)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "\(a).m4a").path))
        store.delete(a)

        store.deleteAll()
        #expect(store.count == 0)
        #expect(store.totalBytes == 0)
        store.deleteAll()
    }

    @Test("录音中的文件收尾前不出现在列表里；上次没收尾的残留（app 被杀）下次打开时删掉")
    func unfinishedRecordings() throws {
        let store = RecordingStore(directory: directory)
        let partial = try store.destination(for: a)
        try Data(repeating: 1, count: 50).write(to: partial)
        store.reload()
        #expect(store.count == 0)

        let reopened = RecordingStore(directory: directory)
        #expect(reopened.count == 0)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    @Test("通话中被杀掉留下的暂存文件：下次打开时补救成正式录音；没录到声音的、已有正式文件的直接删掉")
    func recoversSpoolLeftByKilledApp() async throws {
        let store = RecordingStore(directory: directory)
        // 和通话中一样：写入端开着、追加了两秒声音，没收尾进程就没了（这里是写入端被丢掉）。
        do {
            let writer = RecordingWriter()
            try writer.begin(url: try store.destination(for: a))
            let samples = (0..<16_000).map { Int16(6_000 * sin(Double($0) * 2 * .pi * 300 / 8_000)) }
            samples.withUnsafeBufferPointer { writer.append($0) }
        }
        let spool = RecordingWriter.spoolURL(for: try store.destination(for: a))
        #expect(spool.lastPathComponent == "\(a).recording.caf")
        #expect(FileManager.default.fileExists(atPath: spool.path))
        // 一个只有文件头的（刚开始录就被杀）。
        do {
            let writer = RecordingWriter()
            try writer.begin(url: try store.destination(for: b))
        }
        // 转了一半的 m4a 照旧删掉。
        let c = "0f6c1d2e-0000-4000-8000-000000000002"
        try Data(repeating: 1, count: 50).write(to: try store.destination(for: c))

        let reopened = RecordingStore(directory: directory)
        await reopened.recovery?.value
        #expect(reopened.callIDs == [a])
        #expect(reopened.totalBytes > 1_000)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(leftovers == ["\(a).m4a"])

        // 再打开一次：没有可补救的。
        #expect(RecordingStore(directory: directory).recovery == nil)
    }

    @Test("文件名只用通话 ID：拼不出目录外的路径")
    func rejectsOddIDs() {
        let store = RecordingStore(directory: directory)
        #expect(throws: (any Error).self) { try store.destination(for: "../../etc") }
        #expect(throws: (any Error).self) { try store.destination(for: "") }
        #expect(store.url(for: "../x") == nil)
    }

    @Test("设置页的摘要")
    func summary() {
        #expect(RecordingSummaryText.text(count: 0, bytes: 0) == "无")
        #expect(RecordingSummaryText.text(count: 1, bytes: 1_000) == "1 条 · 0.1 MB")
        #expect(RecordingSummaryText.text(count: 3, bytes: 12_340_000) == "3 条 · 12.3 MB")
        // 英文：条数分单复数。
        #expect(RecordingSummaryText.text(count: 0, bytes: 0, in: .english) == "None")
        #expect(RecordingSummaryText.text(count: 1, bytes: 1_000, in: .english) == "1 recording · 0.1 MB")
        #expect(RecordingSummaryText.text(count: 3, bytes: 12_340_000, in: .english) == "3 recordings · 12.3 MB")
    }
}
