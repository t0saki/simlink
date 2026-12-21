import AVFAudio
import Foundation
import Observation
import SimlinkCalls
import os

/// 声音现在从哪儿出来。贴耳熄屏只在听筒时打开。
nonisolated enum AudioOutputKind: Hashable, Sendable {
    /// 听筒。
    case receiver
    /// 扬声器外放。
    case speaker
    /// 有线耳机、蓝牙、车载、AirPlay 等外接设备。
    case external

    /// 出现任意一个就算外接。宁可漏开贴耳熄屏，也不能戴着耳机时把屏幕熄掉。
    static let externalPorts: Set<AVAudioSession.Port> = [
        .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE,
        .carAudio, .airPlay, .usbAudio, .HDMI, .lineOut,
    ]

    /// - Parameter isSpeakerOn: 扬声器是否开着。由调用方决定信不信路由里的 `builtInSpeaker`：
    ///   会话没激活时 `currentRoute` 常常报的是扬声器，不能据此判断。
    static func classify(outputs: [AVAudioSession.Port], isSpeakerOn: Bool) -> AudioOutputKind {
        if outputs.contains(where: externalPorts.contains) { return .external }
        return isSpeakerOn ? .speaker : .receiver
    }
}

/// `AVAudioSession` 上用到的那几个操作。真机、模拟器用 `SystemAudioSessionBackend`，单元测试换成假的。
@MainActor
protocol AudioSessionBackend: AnyObject {
    /// 输出路由变了（插拔耳机、连蓝牙、系统界面或控制中心切了扬声器）。在主线程调用。
    var onRouteChange: (@MainActor () -> Void)? { get set }
    /// 媒体服务重置了（`mediaServicesWereResetNotification`）：会话的类别、模式、路由覆盖都回到了默认值。在主线程调用。
    var onMediaServicesReset: (@MainActor () -> Void)? { get set }
    var isPlayAndRecord: Bool { get }
    var outputPorts: [AVAudioSession.Port] { get }
    func configureForCall() throws
    func configureForPlayback() throws
    func setActive(_ active: Bool) throws
    func overrideSpeaker(_ on: Bool) throws
}

/// 通话音频会话：通话开始时配好类别，管扬声器开关，观察输出路由。语音的采集和播放在通话引擎里（SimlinkMedia），
/// 引擎不碰 `AVAudioSession`，会话的类别、激活和路由都归这里。
///
/// CallKit 模式下会话由系统激活（`didActivate` → `audioSessionDidChange(isActive:)`），这里不自己 `setActive`；
/// app 内界面模式（模拟器）没人替我们激活：通话进入要出声的阶段（`activateForCallIfManaged`）或录音开始时自己激活，
/// 通话结束时自己释放，并经 `onManagedActivationChange` 报出去，相当于 CallKit 的 didActivate / didDeactivate。
@MainActor
@Observable
final class CallAudioSession: AudioRouteControlling {
    /// 当前输出。界面据此决定要不要贴耳熄屏。
    private(set) var output: AudioOutputKind = .receiver
    /// 通话用的音频会话已激活。
    private(set) var isCallAudioActive = false

    /// 路由在 app 之外切换了扬声器（系统通话界面、控制中心）。`Session` 转给 `CallManager`。
    @ObservationIgnored var onSpeakerRouteChange: (@MainActor (Bool) -> Void)?
    /// 系统激活 / 释放了通话音频会话。`Session` 转给录音。
    @ObservationIgnored var onActivationChange: (@MainActor (Bool) -> Void)?
    /// app 内界面模式下自己激活 / 释放了会话。`Session` 转给 `CallManager.audioSessionDidChange`
    /// （它再转回这里的 `audioSessionDidChange` 和传输层，传输层据此启停音频引擎）。没设时直接调 `audioSessionDidChange`。
    @ObservationIgnored var onManagedActivationChange: (@MainActor (Bool) -> Void)?

    @ObservationIgnored private let backend: any AudioSessionBackend
    @ObservationIgnored private let managesActivation: Bool
    @ObservationIgnored private var isSpeakerOn = false
    @ObservationIgnored private var isInCall = false
    @ObservationIgnored private var activatedForCall = false
    @ObservationIgnored private var activatedForPlayback = false

    /// - Parameter managesActivation: 没有 CallKit 替我们激活会话（app 内界面模式）。
    init(backend: any AudioSessionBackend, managesActivation: Bool) {
        self.backend = backend
        self.managesActivation = managesActivation
        backend.onRouteChange = { [weak self] in self?.routeDidChange() }
        backend.onMediaServicesReset = { [weak self] in self?.mediaServicesDidReset() }
        updateOutput()
    }

    // MARK: - 通话

    /// 有了一通未结束的电话：先把类别配好，CallKit 激活会话时就是通话用的设置。
    func callDidStart() {
        guard !isInCall else { return }
        isInCall = true
        do {
            try backend.configureForCall()
        } catch {
            AppLog.audio.error("配置通话音频会话失败：\((error as NSError).code, privacy: .public)")
        }
        updateOutput()
    }

    func callDidEnd() {
        guard isInCall else { return }
        isInCall = false
        isSpeakerOn = false
        // CallKit 稍后还会发 didDeactivate；先置 false，免得下一通在激活之前信了上一通的路由。
        isCallAudioActive = false
        if activatedForCall {
            activatedForCall = false
            deactivate()
            reportManagedActivation(false)
        }
        updateOutput()
    }

    /// app 内界面模式：通话到了要收发声音的阶段（去电已发出、来电已接听），自己激活会话。
    /// CallKit 模式下什么都不做（系统在执行开始 / 接听动作后激活）。
    func activateForCallIfManaged() {
        guard managesActivation, isInCall, !isCallAudioActive else { return }
        _ = activateManaged()
    }

    /// 录音要开始了：返回会话现在能不能采集。CallKit 模式下没激活就返回 false，等 `onActivationChange`。
    func prepareForCapture() -> Bool {
        guard isInCall else { return false }
        if isCallAudioActive { return true }
        guard managesActivation else { return false }
        return activateManaged()
    }

    private func activateManaged() -> Bool {
        do {
            try backend.configureForCall()
            try backend.setActive(true)
        } catch {
            AppLog.audio.error("激活音频会话失败：\((error as NSError).code, privacy: .public)")
            return false
        }
        activatedForCall = true
        reportManagedActivation(true)
        return isCallAudioActive
    }

    /// 自己激活 / 释放之后，和 CallKit 的回调走同一条路。
    private func reportManagedActivation(_ isActive: Bool) {
        if let onManagedActivationChange {
            onManagedActivationChange(isActive)
        } else {
            audioSessionDidChange(isActive: isActive)
        }
    }

    // MARK: - 录音回放

    /// 回放前切到 `.playback`：通话的 voiceChat 模式下声音会从听筒出来。通话中不回放。
    func beginPlayback() -> Bool {
        guard !isInCall else { return false }
        do {
            try backend.configureForPlayback()
            try backend.setActive(true)
        } catch {
            AppLog.audio.error("激活回放会话失败：\((error as NSError).code, privacy: .public)")
            return false
        }
        activatedForPlayback = true
        return true
    }

    func endPlayback() {
        guard activatedForPlayback else { return }
        activatedForPlayback = false
        // 电话已经进来了：会话归通话，不能在这时释放。
        guard !isInCall else { return }
        deactivate()
    }

    // MARK: - AudioRouteControlling

    func setSpeakerEnabled(_ enabled: Bool) throws {
        // 没激活时改不了路由（真机上会抛错）：先记下，激活时再套用。
        if isCallAudioActive { try backend.overrideSpeaker(enabled) }
        isSpeakerOn = enabled
        updateOutput()
    }

    func audioSessionDidChange(isActive: Bool) {
        guard isActive != isCallAudioActive else { return }
        isCallAudioActive = isActive
        // 激活前按过扬声器的话，这时才真正切过去；以 app 的状态为准，不反过来读路由。
        if isActive { applySpeakerOverride() }
        updateOutput()
        onActivationChange?(isActive)
    }

    // MARK: - 媒体服务重置

    /// 媒体服务重置后会话回到默认类别：有通话时马上重新设成通话用的类别。通话引擎（SimlinkMedia）自己重建音频单元，
    /// 重建前会确认类别已经设好，没设好就退避重试，所以这里设好之后引擎下一次重试就能建出收得到麦克风的单元。
    /// app 内界面模式下会话是我们激活的，一并重新激活；CallKit 模式下激活归系统，不自己激活。扬声器覆盖也要重新套用。
    private func mediaServicesDidReset() {
        AppLog.audio.notice("媒体服务重置")
        guard isInCall else { return }
        do {
            try backend.configureForCall()
            if managesActivation, activatedForCall { try backend.setActive(true) }
        } catch {
            AppLog.audio.error("媒体服务重置后重新配置通话音频会话失败：\((error as NSError).code, privacy: .public)")
        }
        if isCallAudioActive { applySpeakerOverride() }
        updateOutput()
    }

    // MARK: - 路由

    /// 只有 CallKit 激活了的通话会话报的路由才可信。未激活时 `currentRoute` 常常是扬声器；
    /// app 内界面模式（模拟器）没有听筒，路由永远是扬声器，信了它扬声器按钮会自己亮起来。
    private var trustsRoute: Bool {
        !managesActivation && isCallAudioActive && backend.isPlayAndRecord
    }

    private func routeDidChange() {
        if trustsRoute {
            let onSpeaker = backend.outputPorts.contains(.builtInSpeaker)
            if onSpeaker != isSpeakerOn {
                isSpeakerOn = onSpeaker
                onSpeakerRouteChange?(onSpeaker)
            }
        }
        updateOutput()
    }

    private func updateOutput() {
        let outputs = backend.outputPorts
        let speaker = trustsRoute ? outputs.contains(.builtInSpeaker) : isSpeakerOn
        let kind = AudioOutputKind.classify(outputs: outputs, isSpeakerOn: speaker)
        if kind != output { output = kind }
    }

    private func applySpeakerOverride() {
        guard isSpeakerOn else { return }
        do {
            try backend.overrideSpeaker(true)
        } catch {
            AppLog.audio.error("切到扬声器失败：\((error as NSError).code, privacy: .public)")
        }
    }

    private func deactivate() {
        do {
            try backend.setActive(false)
        } catch {
            AppLog.audio.error("释放音频会话失败：\((error as NSError).code, privacy: .public)")
        }
    }
}

// MARK: - 真实实现

@MainActor
final class SystemAudioSessionBackend: AudioSessionBackend {
    var onRouteChange: (@MainActor () -> Void)?
    var onMediaServicesReset: (@MainActor () -> Void)?

    private let session = AVAudioSession.sharedInstance()
    private var observers: [any NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onRouteChange?() }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onMediaServicesReset?() }
            },
        ]
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    var isPlayAndRecord: Bool { session.category == .playAndRecord }

    var outputPorts: [AVAudioSession.Port] { session.currentRoute.outputs.map(\.portType) }

    func configureForCall() throws {
        try Self.configureCallCategory()
    }

    /// 通话用的类别和模式。CallKit 适配器在每次向系统报告来电、请求去电之前也同步调一次：
    /// 系统激活会话时类别已经是通话用的，`didActivate` 才可靠（Apple DTS 给的做法）。
    static func configureCallCategory() throws {
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
    }

    func configureForPlayback() throws {
        try session.setCategory(.playback, mode: .spokenAudio)
    }

    func setActive(_ active: Bool) throws {
        if active {
            try session.setActive(true)
        } else {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func overrideSpeaker(_ on: Bool) throws {
        do {
            try session.overrideOutputAudioPort(on ? .speaker : .none)
        } catch {
            #if targetEnvironment(simulator)
            // 模拟器没有听筒，这个调用常常失败；按成功处理，否则扬声器按钮点不动。
            AppLog.audio.info("模拟器上切换扬声器失败，忽略")
            #else
            throw error
            #endif
        }
    }
}

/// 什么都不做：单元测试宿主里不碰真实的音频会话。
@MainActor
final class InertAudioSessionBackend: AudioSessionBackend {
    var onRouteChange: (@MainActor () -> Void)?
    var onMediaServicesReset: (@MainActor () -> Void)?
    var isPlayAndRecord: Bool { false }
    var outputPorts: [AVAudioSession.Port] { [] }
    func configureForCall() throws {}
    func configureForPlayback() throws {}
    func setActive(_ active: Bool) throws {}
    func overrideSpeaker(_ on: Bool) throws {}
}
