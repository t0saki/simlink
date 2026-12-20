import AVFAudio
import Foundation
import Observation
import os

/// 通话详情里回放一条录音。播放前把会话切到 `.playback`（通话的 voiceChat 模式下会从听筒出声），停下后释放。
@MainActor
@Observable
final class RecordingPlayer {
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    /// 文件打不开（被删了、损坏）。
    private(set) var isUnavailable = false

    @ObservationIgnored private let audio: CallAudioSession
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    init(url: URL, audio: CallAudioSession) {
        self.audio = audio
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.prepareToPlay()
            self.player = player
            duration = player.duration
        } catch {
            AppLog.audio.error("打开录音失败：\((error as NSError).code, privacy: .public)")
            isUnavailable = true
        }
    }

    func toggle() {
        isPlaying ? stop() : play()
    }

    func play() {
        guard let player, !isPlaying, audio.beginPlayback() else { return }
        guard player.play() else {
            audio.endPlayback()
            return
        }
        isPlaying = true
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                self?.tick()
            }
        }
    }

    /// 暂停在当前位置。离开页面、电话进来时也走这里。
    func stop() {
        guard isPlaying else { return }
        player?.pause()
        finishPlaying()
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(max(0, time), duration)
        currentTime = player.currentTime
    }

    private func tick() {
        guard let player, isPlaying else { return }
        currentTime = player.currentTime
        // 播完（播放器自己回到开头）或被系统打断。
        if !player.isPlaying { finishPlaying() }
    }

    private func finishPlaying() {
        isPlaying = false
        ticker?.cancel()
        ticker = nil
        currentTime = player?.currentTime ?? 0
        audio.endPlayback()
    }
}
