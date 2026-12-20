import AVFAudio
import Foundation
import Observation

/// 通话录音的采集来源。一通电话一个文件：`begin` 开文件，`pause` / `resume` 在同一个文件里续写，`end` 收尾落盘。
///
/// 现在还没有对方的声音可录（SIP 栈没接上），`MicrophoneCapture` 只录本机麦克风。接入 SIP 栈后换成
/// 能把双方声音混在一起写文件的实现（比如包一层 linphone 的通话录音），`CallRecorder` 的开关、存储和回放都不用改。
@MainActor
protocol AudioCapturing: AnyObject {
    func begin(url: URL) throws
    func pause()
    func resume() throws
    func end()
}

struct AudioCaptureError: Error {}

/// 用 `AVAudioRecorder` 录本机麦克风：单声道 AAC，16 kHz、约 32 kbps，语音够用，一小时约 14 MB。
@MainActor
final class MicrophoneCapture: AudioCapturing {
    private var recorder: AVAudioRecorder?

    private static let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 32_000,
    ]

    func begin(url: URL) throws {
        let recorder = try AVAudioRecorder(url: url, settings: Self.settings)
        guard recorder.record() else { throw AudioCaptureError() }
        self.recorder = recorder
    }

    func pause() {
        recorder?.pause()
    }

    func resume() throws {
        guard let recorder, recorder.record() else { throw AudioCaptureError() }
    }

    func end() {
        recorder?.stop()
        recorder = nil
    }
}

/// 什么都不录：单元测试宿主里不碰麦克风。
@MainActor
final class InertCapture: AudioCapturing {
    func begin(url: URL) throws { throw AudioCaptureError() }
    func pause() {}
    func resume() throws { throw AudioCaptureError() }
    func end() {}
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
