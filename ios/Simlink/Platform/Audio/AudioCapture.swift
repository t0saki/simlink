import AVFAudio
import Foundation
import Observation
import SimlinkMedia
import os

/// 通话录音的采集来源。一通电话一个文件：`begin` 开文件，`pause` / `resume` 在同一个文件里续写，`end` 收尾落盘。
@MainActor
protocol AudioCapturing: AnyObject {
    /// 开始写 `url`（`RecordingStore.destination(for:)` 给的位置）。
    func begin(url: URL) throws
    func pause()
    func resume() throws
    /// 收尾。文件写好或确定写不成时在主线程上调 `completion`，参数是 `begin` 给的位置上有没有一个完整的录音。
    /// 可能当场调用，也可能稍后（收尾要转码时放到后台做，不占主线程）。
    func end(completion: @escaping @MainActor (Bool) -> Void)
}

struct AudioCaptureError: Error {}

/// 录通话引擎混好的双方声音（`SimlinkMedia.RecordingWriter`）：开始时把写入端挂到当前通话的引擎上，收尾时摘下。
///
/// 写入端在通话期间往 `<callID>.recording.caf` 里追加 PCM（进程被杀也留下可读的文件，`RecordingStore` 下次启动时补救），
/// 收尾时转成 8 kHz 单声道 AAC 写到 `begin` 给的位置。转码在后台做，做完回主线程报结果。
/// 一路声音都没收到（比如走 mock 的假信令，没有音频）时不留文件。
@MainActor
final class EngineRecordingCapture: AudioCapturing {
    private let tap: any CallRecordingTap
    private var writer: RecordingWriter?
    private var destination: URL?

    init(tap: any CallRecordingTap) {
        self.tap = tap
    }

    func begin(url: URL) throws {
        guard writer == nil else { throw AudioCaptureError() }
        let writer = RecordingWriter()
        try writer.begin(url: url)
        self.writer = writer
        destination = url
        tap.recordingSink = writer
    }

    func pause() {
        writer?.pause()
    }

    func resume() throws {
        guard let writer else { throw AudioCaptureError() }
        try writer.resume()
    }

    func end(completion: @escaping @MainActor (Bool) -> Void) {
        guard let writer, let destination else {
            completion(false)
            return
        }
        self.writer = nil
        self.destination = nil
        if tap.recordingSink === writer { tap.recordingSink = nil }
        Task.detached(priority: .utility) {
            let saved = Self.finalize(writer, destination: destination)
            await MainActor.run { completion(saved) }
        }
    }

    /// 转码收尾。返回目标位置上有没有可用的录音。
    private nonisolated static func finalize(_ writer: RecordingWriter, destination: URL) -> Bool {
        let hasAudio = writer.recordedDuration > .zero
        do {
            try writer.end()
        } catch {
            // 有声音时留着暂存文件：下次启动时 `RecordingStore` 再试着转一次。
            AppLog.audio.error("录音收尾失败：\(String(describing: error), privacy: .public)")
            if !hasAudio { try? FileManager.default.removeItem(at: RecordingWriter.spoolURL(for: destination)) }
            return false
        }
        guard hasAudio else {
            AppLog.audio.notice("这通没有收到任何声音，不保存录音")
            try? FileManager.default.removeItem(at: destination)
            return false
        }
        return true
    }
}

/// 什么都不录：单元测试宿主里不碰音频。
@MainActor
final class InertCapture: AudioCapturing {
    func begin(url: URL) throws { throw AudioCaptureError() }
    func pause() {}
    func resume() throws { throw AudioCaptureError() }
    func end(completion: @escaping @MainActor (Bool) -> Void) { completion(false) }
}

// MARK: - 麦克风权限

nonisolated enum MicrophoneStatus: Hashable, Sendable {
    case undetermined
    case denied
    case granted
}

@MainActor
protocol MicrophoneAccess: AnyObject {
    var status: MicrophoneStatus { get }
    /// 重新读一次（用户可能刚从系统设置回来）。
    func refresh()
    /// 弹系统的权限请求；已经决定过的直接返回结果。
    func request() async -> Bool
}

@MainActor
@Observable
final class SystemMicrophoneAccess: MicrophoneAccess {
    private(set) var status: MicrophoneStatus

    init() {
        status = Self.read()
    }

    func refresh() {
        let current = Self.read()
        if current != status { status = current }
    }

    func request() async -> Bool {
        let granted = await AVAudioApplication.requestRecordPermission()
        refresh()
        return granted
    }

    private static func read() -> MicrophoneStatus {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: .granted
        case .denied: .denied
        default: .undetermined
        }
    }
}

/// 单元测试宿主里用：当作被拒绝，永远不弹系统请求。
@MainActor
final class InertMicrophoneAccess: MicrophoneAccess {
    var status: MicrophoneStatus { .denied }
    func refresh() {}
    func request() async -> Bool { false }
}
