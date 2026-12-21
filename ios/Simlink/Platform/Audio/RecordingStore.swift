import Foundation
import Observation
import SimlinkMedia
import os

/// 本机的通话录音文件：`Application Support/Simlink/Recordings/<callID>.m4a`（单声道 AAC），一通电话一个。
///
/// 只放在这台设备上：不上传网关，也不进 iCloud 备份（换机恢复后要重新配对，配对时本来就会清空）。
///
/// 录音中的文件不出现在列表里：
/// - 通话期间 `RecordingWriter` 往 `<callID>.recording.caf` 里追加原始 PCM（暂存文件，任何时刻都是可读的 CAF）；
/// - 收尾时转成 `<callID>.recording.m4a`，再由 `commit` 改名成正式文件。
///
/// 打开时清理上次的残留：暂存文件说明 app 在通话中被杀掉了，先把它补救成正式录音（`RecordingWriter.recover`，
/// 在后台做，做完刷新列表）；转了一半的 m4a 缺了索引放不出来，直接删掉。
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
    private static let spoolExtension = "caf"
    /// 比这小的暂存文件当作没录到声音：CAF 文件头 68 字节，再加不到 1/16 秒的样本。
    private nonisolated static let minimumSpoolBytes = 1_024

    /// 补救上次残留的暂存文件（没有残留时为 nil）。测试里等它做完。
    @ObservationIgnored private(set) var recovery: Task<Void, Never>?

    init(directory: URL = RecordingStore.defaultDirectory) {
        self.directory = directory
        let spools = removeUnfinished()
        reload()
        if !spools.isEmpty {
            recovery = Task { [weak self] in
                let recovered = await Task.detached(priority: .utility) { Self.recover(spools) }.value
                if recovered > 0 { self?.reload() }
            }
        }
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

    /// 一个要补救的暂存文件和它对应的正式录音位置。
    private nonisolated struct Spool: Sendable {
        let spool: URL
        let destination: URL
    }

    /// 删掉上次没收尾的 m4a，返回要补救的暂存文件。
    private func removeUnfinished() -> [Spool] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var spools: [Spool] = []
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            guard name.hasSuffix(Self.unfinishedSuffix) else { continue }
            let id = String(name.dropLast(Self.unfinishedSuffix.count))
            if file.pathExtension.lowercased() == Self.spoolExtension, let destination = fileURL(for: id) {
                spools.append(Spool(spool: file, destination: destination))
            } else {
                AppLog.audio.notice("删掉上次没收尾的录音")
                try? FileManager.default.removeItem(at: file)
            }
        }
        return spools
    }

    /// 把暂存文件转成正式录音，返回转成了几个。转不了的（太短、已经有正式文件、文件坏了）直接删掉。
    private nonisolated static func recover(_ spools: [Spool]) -> Int {
        var recovered = 0
        for item in spools {
            let size = (try? item.spool.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size >= minimumSpoolBytes, !FileManager.default.fileExists(atPath: item.destination.path) else {
                try? FileManager.default.removeItem(at: item.spool)
                continue
            }
            do {
                try RecordingWriter.recover(spool: item.spool, to: item.destination)
                recovered += 1
                AppLog.audio.notice("补救了上次通话中断时的录音")
            } catch {
                AppLog.audio.error("补救录音失败：\(String(describing: error), privacy: .public)")
                try? FileManager.default.removeItem(at: item.spool)
            }
        }
        return recovered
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
