import Foundation
import Observation
import os

/// 通话录音的状态机。一通电话最多一个文件：通话中关掉再打开是暂停 / 继续，接着写同一个文件；
/// 通话结束时收尾落盘，交给 `RecordingStore`。
///
/// "开始"可能早于能采集的时刻：麦克风权限还没决定时先请求；CallKit 模式下音频会话还没激活时先记着，
/// 等 `audioSessionDidChange(isActive: true)` 再真正开始。会话中途失效时暂停，重新激活后接着录。
@MainActor
@Observable
final class CallRecorder {
    enum State: Hashable {
        case idle
        case waitingForPermission
        /// 想录，但音频会话还没激活（或中途失效了）。
        case waitingForAudio
        case recording
        case paused
    }

    enum Failure: Hashable {
        case microphoneDenied
        case couldNotStart
    }

    private(set) var state: State = .idle
    /// 正在为哪通电话录（含暂停、等待中）。
    private(set) var callID: String?
    /// 最近一次没能开始的原因；成功开始后清空。
    private(set) var lastFailure: Failure?

    /// 用户眼里的"在录"：正在写文件，或者已经要求了、正等权限或音频会话。
    var isOn: Bool {
        switch state {
        case .waitingForPermission, .waitingForAudio, .recording: true
        case .idle, .paused: false
        }
    }

    func isOn(for callID: String) -> Bool {
        isOn && self.callID == callID
    }

    @ObservationIgnored private let store: RecordingStore
    @ObservationIgnored private let capture: any AudioCapturing
    @ObservationIgnored private let microphone: any MicrophoneAccess
    @ObservationIgnored private let prepareAudio: @MainActor () -> Bool
    @ObservationIgnored private let isInForeground: @MainActor () -> Bool
    @ObservationIgnored private let recordsByDefault: @MainActor () -> Bool
    /// 这通电话的文件已经开始写了。
    @ObservationIgnored private var fileStarted = false
    /// 暂停、收尾时加一：权限请求回来时据此判断这次"开始"是否已经作废。
    @ObservationIgnored private var generation = 0

    /// - Parameters:
    ///   - prepareAudio: 音频会话现在能不能采集（app 内界面模式下顺便激活它）。
    ///   - isInForeground: 后台（锁屏接听）时不弹权限请求。
    ///   - recordsByDefault: 设置里的"默认录音"。
    init(
        store: RecordingStore,
        capture: any AudioCapturing,
        microphone: any MicrophoneAccess,
        prepareAudio: @escaping @MainActor () -> Bool,
        isInForeground: @escaping @MainActor () -> Bool,
        recordsByDefault: @escaping @MainActor () -> Bool
    ) {
        self.store = store
        self.capture = capture
        self.microphone = microphone
        self.prepareAudio = prepareAudio
        self.isInForeground = isInForeground
        self.recordsByDefault = recordsByDefault
    }

    // MARK: - 操作

    /// 电话接通了：开着"默认录音"就自动开始。
    func callDidConnect(callID: String) async {
        guard recordsByDefault() else { return }
        await start(callID: callID)
    }

    /// 开始或继续录这通。返回没能开始的原因（等音频会话不算失败）。
    @discardableResult
    func start(callID: String) async -> Failure? {
        if let current = self.callID, current != callID { finish() }
        guard !isOn else { return nil }
        self.callID = callID
        let generation = generation

        switch microphone.status {
        case .granted:
            break
        case .denied:
            return fail(.microphoneDenied)
        case .undetermined:
            guard isInForeground() else {
                // 锁屏接听时弹不出权限请求。这通不录，下次在前台时再问。
                AppLog.audio.notice("麦克风权限还没决定、app 在后台，这通不录音")
                return nil
            }
            state = .waitingForPermission
            let granted = await microphone.request()
            guard generation == self.generation, self.callID == callID, state == .waitingForPermission else { return nil }
            guard granted else { return fail(.microphoneDenied) }
        }
        return proceed()
    }

    /// 暂停。文件留着，同一通里再开始会接着写。
    func pause() {
        switch state {
        case .recording:
            capture.pause()
            state = .paused
        case .waitingForPermission, .waitingForAudio:
            generation += 1
            state = fileStarted ? .paused : .idle
        case .idle, .paused:
            break
        }
    }

    /// 通话音频会话激活或失效（CallKit 的 didActivate / didDeactivate）。
    func audioSessionDidChange(isActive: Bool) {
        if isActive {
            if state == .waitingForAudio { proceed() }
        } else if state == .recording {
            capture.pause()
            state = .waitingForAudio
        }
    }

    /// 通话结束：收尾落盘。没有在录时是空操作。
    ///
    /// 采集收尾可能要转码（在后台做），录音在收尾完成后才出现在 `RecordingStore` 里；状态在这里当场回到 `.idle`。
    func finish() {
        generation += 1
        if fileStarted, let callID {
            let store = store
            capture.end { saved in
                if saved {
                    store.commit(callID)
                    AppLog.audio.info("录音已保存 \(callID.prefix(8), privacy: .public)")
                } else {
                    store.discardUnfinished(callID)
                }
            }
        }
        fileStarted = false
        state = .idle
        callID = nil
    }

    // MARK: - 内部

    @discardableResult
    private func proceed() -> Failure? {
        guard prepareAudio() else {
            state = .waitingForAudio
            return nil
        }
        guard let callID else { return nil }
        do {
            if fileStarted {
                try capture.resume()
            } else {
                let url = try store.destination(for: callID)
                do {
                    try capture.begin(url: url)
                } catch {
                    store.discardUnfinished(callID)
                    throw error
                }
                fileStarted = true
            }
        } catch {
            return fail(.couldNotStart)
        }
        state = .recording
        lastFailure = nil
        return nil
    }

    private func fail(_ failure: Failure) -> Failure {
        switch failure {
        case .microphoneDenied: AppLog.audio.notice("没有麦克风权限，不能录音")
        case .couldNotStart: AppLog.audio.error("录音没能开始")
        }
        lastFailure = failure
        state = fileStarted ? .paused : .idle
        return failure
    }
}

/// 设置页"默认录音"的存储。
nonisolated enum RecordingSettings {
    static let recordByDefaultKey = "recordCallsByDefault"

    static var recordsByDefault: Bool {
        UserDefaults.standard.bool(forKey: recordByDefaultKey)
    }
}
