import Foundation
import UIKit

/// `Session` 里和音频、录音有关的依赖。单元测试换成假的，不碰真实的音频会话和麦克风。
struct CallAudioDependencies {
    var backend: any AudioSessionBackend
    /// 没有 CallKit 替我们激活音频会话（app 内界面模式）。
    var managesActivation: Bool
    /// 录音的采集。参数是通话的录音样本来源（`Session` 的通话传输层），会话建好传输层之后调用一次。
    var makeCapture: @MainActor (any CallRecordingTap) -> any AudioCapturing
    var microphone: any MicrophoneAccess
    var recordingsDirectory: URL
    var recordsByDefault: @MainActor () -> Bool
    var isInForeground: @MainActor () -> Bool

    static func live() -> CallAudioDependencies {
        // 单元测试宿主也会走到 `Session.open`：那里不能碰真实音频。
        if CallUIMode.isTestHost {
            return inert(recordingsDirectory: URL.temporaryDirectory.appending(path: "simlink-test-recordings-\(UUID().uuidString)"))
        }
        return CallAudioDependencies(
            backend: SystemAudioSessionBackend(),
            managesActivation: !CallUIMode.usesCallKit,
            makeCapture: { EngineRecordingCapture(tap: $0) },
            microphone: SystemMicrophoneAccess(),
            recordingsDirectory: RecordingStore.defaultDirectory,
            recordsByDefault: { RecordingSettings.recordsByDefault },
            isInForeground: { UIApplication.shared.applicationState == .active }
        )
    }

    /// 什么都不录、不碰音频会话。
    static func inert(recordingsDirectory: URL) -> CallAudioDependencies {
        CallAudioDependencies(
            backend: InertAudioSessionBackend(),
            managesActivation: false,
            makeCapture: { _ in InertCapture() },
            microphone: InertMicrophoneAccess(),
            recordingsDirectory: recordingsDirectory,
            recordsByDefault: { false },
            isInForeground: { false }
        )
    }
}
