import Foundation
import Observation
import os

/// 本机的通话录音文件：`Application Support/Simlink/Recordings/<callID>.m4a`，一通电话一个。
///
/// 只放在这台设备上：不上传网关，也不进 iCloud 备份（换机恢复后要重新配对，配对时本来就会清空）。
///
/// 录音中写的是 `<callID>.recording.m4a`，收尾后才改名成正式文件：录到一半 app 被杀掉时，m4a 缺了索引放不出来，
/// 不能出现在列表里；这种残留下次打开时删掉。
@MainActor
@Observable
final class RecordingStore {
    /// 有录音的通话 ID（小写）。列表和详情据此显示录音标记。
    private(set) var callIDs: Set<String> = []
    private(set) var totalBytes: Int64 = 0

    @ObservationIgnored let directory: URL

    static var defaultDirectory: URL {
        URL.applicationSupportDirectory
            .appending(path: "Simlink", directoryHint: .isDirectory)
            .appending(path: "Recordings", directoryHint: .isDirectory)
    }

    static let fileExtension = "m4a"
    private static let unfinishedSuffix = ".recording"

    init(directory: URL = RecordingStore.defaultDirectory) {
        self.directory = directory
        removeUnfinished()
        reload()
    }

    var count: Int { callIDs.count }

    func contains(_ callID: String) -> Bool {
        callIDs.contains(callID.lowercased())
    }

    /// 已有录音的文件；没有时为 nil。
    func url(for callID: String) -> URL? {
        guard contains(callID), let url = fileURL(for: callID) else { return nil }
        return url
    }

    /// 录音中要写入的文件位置，目录不存在时先建好。收尾后调 `commit`。
    func destination(for callID: String) throws -> URL {
        guard let url = unfinishedURL(for: callID) else { throw AudioCaptureError() }
        try prepareDirectory()
        return url
    }

    /// 录音收尾了：改成正式文件，出现在列表里。
    func commit(_ callID: String) {
        guard let from = unfinishedURL(for: callID), let to = fileURL(for: callID) else { return }
        do {
            if FileManager.default.fileExists(atPath: to.path) { try FileManager.default.removeItem(at: to) }
            try FileManager.default.moveItem(at: from, to: to)
        } catch {
            AppLog.audio.error("保存录音失败：\((error as NSError).code, privacy: .public)")
        }
        reload()
    }

    /// 没能开始的录音可能留下一个空文件。
    func discardUnfinished(_ callID: String) {
        guard let url = unfinishedURL(for: callID) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 重新扫一遍目录。录音收尾、删除后都会调用。
    func reload() {
        let keys: Set<URLResourceKey> = [.fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        )) ?? []
        var ids: Set<String> = []
        var bytes: Int64 = 0
        for file in files where file.pathExtension == Self.fileExtension {
            let id = file.deletingPathExtension().lastPathComponent
            guard Self.isValidCallID(id) else { continue }
            ids.insert(id)
            bytes += Int64((try? file.resourceValues(forKeys: keys))?.fileSize ?? 0)
        }
        if ids != callIDs { callIDs = ids }
        if bytes != totalBytes { totalBytes = bytes }
    }

    func delete(_ callID: String) {
        guard let url = fileURL(for: callID) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            AppLog.audio.error("删除录音失败：\((error as NSError).code, privacy: .public)")
        }
        reload()
    }

    func deleteAll() {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            AppLog.audio.error("删除全部录音失败：\((error as NSError).code, privacy: .public)")
        }
        reload()
    }

    // MARK: - 内部

    /// 通话 ID 是服务端给的 UUID；只认十六进制和连字符，免得奇怪的 ID 拼出目录外的路径。
    nonisolated static func isValidCallID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    private func fileURL(for callID: String) -> URL? {
        let id = callID.lowercased()
        guard Self.isValidCallID(id) else { return nil }
        return directory.appending(path: "\(id).\(Self.fileExtension)", directoryHint: .notDirectory)
    }

    private func unfinishedURL(for callID: String) -> URL? {
        let id = callID.lowercased()
        guard Self.isValidCallID(id) else { return nil }
        return directory.appending(path: "\(id)\(Self.unfinishedSuffix).\(Self.fileExtension)", directoryHint: .notDirectory)
    }

    private func removeUnfinished() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.deletingPathExtension().lastPathComponent.hasSuffix(Self.unfinishedSuffix) {
            AppLog.audio.notice("删掉上次没收尾的录音")
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func prepareDirectory() throws {
        guard !FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try? url.setResourceValues(values)
    }
}
