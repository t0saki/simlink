import AVFAudio
import Foundation
import SimlinkCalls
import SimlinkCore
import Testing
@testable import Simlink

@MainActor
@Suite("通话音频会话与屏幕行为")
struct CallAudioTests {
    // MARK: - 输出判定

    @Test("输出判定：外接设备优先，其次扬声器，否则听筒")
    func classify() {
        #expect(AudioOutputKind.classify(outputs: [.builtInReceiver], isSpeakerOn: false) == .receiver)
        #expect(AudioOutputKind.classify(outputs: [.builtInSpeaker], isSpeakerOn: true) == .speaker)
        for port: AVAudioSession.Port in [.headphones, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .carAudio, .airPlay, .usbAudio, .HDMI, .lineOut] {
            #expect(AudioOutputKind.classify(outputs: [port], isSpeakerOn: true) == .external, "\(port.rawValue)")
        }
        #expect(AudioOutputKind.classify(outputs: [.builtInSpeaker, .airPlay], isSpeakerOn: true) == .external)
    }

    @Test("CallKit 模式：会话没激活时路由报扬声器也不算扬声器；扬声器开关先记下，激活时才套用")
    func inactiveRouteIsNotTrusted() throws {
        let backend = FakeAudioBackend()
        backend.outputPorts = [.builtInSpeaker]
        let audio = CallAudioSession(backend: backend, managesActivation: false)
        audio.callDidStart()
        #expect(backend.isPlayAndRecord)
        #expect(audio.output == .receiver)
        #expect(backend.activeHistory.isEmpty, "CallKit 模式下不自己激活")

        try audio.setSpeakerEnabled(true)
        #expect(backend.overrides.isEmpty)
        #expect(audio.output == .speaker)
        backend.outputPorts = [.builtInReceiver]
        audio.audioSessionDidChange(isActive: true)
        #expect(backend.overrides == [true])
    }

    @Test("CallKit 模式：激活后系统那边切了扬声器，同步回 app；外接耳机时不贴耳熄屏")
    func syncsExternalSpeakerChanges() {
        let backend = FakeAudioBackend()
        let audio = CallAudioSession(backend: backend, managesActivation: false)
        var reported: [Bool] = []
        audio.onSpeakerRouteChange = { reported.append($0) }
        audio.callDidStart()

        backend.changeRoute(to: [.builtInSpeaker])
        #expect(reported.isEmpty, "没激活时的路由不同步")

        backend.outputPorts = [.builtInReceiver]
        audio.audioSessionDidChange(isActive: true)
        #expect(audio.output == .receiver)
        backend.changeRoute(to: [.builtInSpeaker])
        #expect(reported == [true])
        #expect(audio.output == .speaker)
        #expect(backend.overrides.isEmpty, "不回头再设路由")
        backend.changeRoute(to: [.bluetoothHFP])
        #expect(reported == [true, false])
        #expect(audio.output == .external)
    }

    @Test("app 内界面模式：录音时自己激活，通话结束时释放；路由不同步回 app")
    func inAppModeActivation() {
        let backend = FakeAudioBackend()
        let audio = CallAudioSession(backend: backend, managesActivation: true)
        var reported: [Bool] = []
        audio.onSpeakerRouteChange = { reported.append($0) }
        #expect(!audio.prepareForCapture(), "没有通话时不激活")

        audio.callDidStart()
        #expect(audio.prepareForCapture())
        #expect(backend.activeHistory == [true])
        // 模拟器没有听筒，路由永远是扬声器。
        backend.changeRoute(to: [.builtInSpeaker])
        #expect(reported.isEmpty)
        #expect(audio.output == .receiver)

        audio.callDidEnd()
        #expect(backend.activeHistory == [true, false])
    }

    @Test("app 内界面模式：通话到了出声的阶段自己激活，并像 CallKit 的 didActivate 一样报出去；结束时释放并报失效")
    func inAppModeReportsActivation() {
        let backend = FakeAudioBackend()
        let audio = CallAudioSession(backend: backend, managesActivation: true)
        var managed: [Bool] = []
        var recorder: [Bool] = []
        // Session 里这一路是 CallManager.audioSessionDidChange：转给传输层，再转回这里。
        audio.onManagedActivationChange = { [weak audio] isActive in
            managed.append(isActive)
            audio?.audioSessionDidChange(isActive: isActive)
        }
        audio.onActivationChange = { recorder.append($0) }

        audio.activateForCallIfManaged()
        #expect(backend.activeHistory.isEmpty, "没有通话时不激活")

        audio.callDidStart()
        audio.activateForCallIfManaged()
        audio.activateForCallIfManaged()
        #expect(backend.activeHistory == [true])
        #expect(managed == [true])
        #expect(recorder == [true])
        #expect(audio.isCallAudioActive)
        #expect(audio.prepareForCapture(), "录音直接用已激活的会话")
        #expect(backend.activeHistory == [true])

        audio.callDidEnd()
        #expect(backend.activeHistory == [true, false])
        #expect(managed == [true, false])
        #expect(!audio.isCallAudioActive)
    }

    @Test("媒体服务重置：通话中重新设好通话类别并重新套用扬声器；CallKit 模式下不自己激活；没有通话时不动")
    func mediaServicesResetCallKit() throws {
        let backend = FakeAudioBackend()
        let audio = CallAudioSession(backend: backend, managesActivation: false)
        backend.resetMediaServices()
        #expect(!backend.isPlayAndRecord, "没有通话时不动会话")

        audio.callDidStart()
        audio.audioSessionDidChange(isActive: true)
        try audio.setSpeakerEnabled(true)
        backend.resetMediaServices()
        #expect(backend.isPlayAndRecord, "通话中要重新设好类别，引擎才能重建出收得到麦克风的音频单元")
        #expect(backend.overrides == [true])
        #expect(backend.activeHistory.isEmpty, "CallKit 模式下激活归系统")
    }

    @Test("媒体服务重置：app 内界面模式下自己激活过的会话重新激活")
    func mediaServicesResetInAppMode() {
        let backend = FakeAudioBackend()
        let audio = CallAudioSession(backend: backend, managesActivation: true)
        audio.callDidStart()
        audio.activateForCallIfManaged()
        #expect(backend.activeHistory == [true])
        backend.resetMediaServices()
        #expect(backend.isPlayAndRecord)
        #expect(backend.activeHistory == [true, true])
    }

    @Test("CallKit 模式：不自己激活，也不报激活")
    func callKitModeDoesNotActivate() {
        let backend = FakeAudioBackend()
        let audio = CallAudioSession(backend: backend, managesActivation: false)
        var managed: [Bool] = []
        audio.onManagedActivationChange = { managed.append($0) }
        audio.callDidStart()
        audio.activateForCallIfManaged()
        audio.callDidEnd()
        #expect(backend.activeHistory.isEmpty)
        #expect(managed.isEmpty)
    }

    @Test("回放：通话中不回放；电话进来后结束回放不释放会话")
    func playback() {
        let backend = FakeAudioBackend()
        let audio = CallAudioSession(backend: backend, managesActivation: false)
        #expect(audio.beginPlayback())
        #expect(!backend.isPlayAndRecord)
        audio.endPlayback()
        #expect(backend.activeHistory == [true, false])

        #expect(audio.beginPlayback())
        audio.callDidStart()
        audio.endPlayback()
        #expect(backend.activeHistory == [true, false, true], "会话归通话了")
        #expect(!audio.beginPlayback())
    }

    @Test("激活 / 失效转给录音")
    func activationForwarded() {
        let audio = CallAudioSession(backend: FakeAudioBackend(), managesActivation: false)
        var events: [Bool] = []
        audio.onActivationChange = { events.append($0) }
        audio.callDidStart()
        #expect(!audio.prepareForCapture())
        audio.audioSessionDidChange(isActive: true)
        #expect(audio.prepareForCapture())
        audio.audioSessionDidChange(isActive: true)
        audio.audioSessionDidChange(isActive: false)
        #expect(events == [true, false])
    }

    // MARK: - 贴耳熄屏、常亮

    private func call(_ phase: CallPhase, direction: CallRecord.Direction = .outgoing) -> CallSession {
        CallSession(id: "c1", peer: "+8613800138000", direction: direction, phase: phase, startedAt: Date())
    }

    @Test("贴耳熄屏：去电、接通中、通话中且听筒出声时开；振铃来电、结束、扬声器、耳机时关")
    func proximity() {
        for phase: CallPhase in [.dialing, .remoteRinging, .connecting, .active] {
            #expect(CallDeviceBehavior.usesProximitySensor(call: call(phase), output: .receiver), "\(phase)")
        }
        #expect(!CallDeviceBehavior.usesProximitySensor(call: call(.incomingRinging, direction: .incoming), output: .receiver))
        #expect(!CallDeviceBehavior.usesProximitySensor(call: call(.ended(.localHangUp)), output: .receiver))
        #expect(!CallDeviceBehavior.usesProximitySensor(call: call(.active), output: .speaker))
        #expect(!CallDeviceBehavior.usesProximitySensor(call: call(.active), output: .external))
        #expect(!CallDeviceBehavior.usesProximitySensor(call: nil, output: .receiver))
    }

    @Test("常亮：有未结束的通话且全屏界面开着")
    func keepsAwake() {
        #expect(CallDeviceBehavior.keepsScreenAwake(call: call(.active), showsFullScreen: true))
        #expect(CallDeviceBehavior.keepsScreenAwake(call: call(.incomingRinging, direction: .incoming), showsFullScreen: true))
        #expect(!CallDeviceBehavior.keepsScreenAwake(call: call(.active), showsFullScreen: false), "收起后照常锁屏")
        #expect(!CallDeviceBehavior.keepsScreenAwake(call: call(.ended(.remoteHangUp)), showsFullScreen: true))
        #expect(!CallDeviceBehavior.keepsScreenAwake(call: nil, showsFullScreen: false))
    }
}
