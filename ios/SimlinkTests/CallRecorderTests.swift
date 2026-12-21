import Foundation
import Testing
@testable import Simlink

@MainActor
@Suite("通话录音状态机")
struct CallRecorderTests {
    final class Box {
        var audioReady = true
        var foreground = true
        var recordsByDefault = false
    }

    let callID = "c26eaee3-2404-4c2c-be39-a44bc0f511a8"
    let store = RecordingStore(directory: TestDirectory.make())
    let capture = FakeCapture()
    let box = Box()

    func makeRecorder(_ microphone: FakeMicrophone = FakeMicrophone(.granted)) -> CallRecorder {
        let box = box
        return CallRecorder(
            store: store,
            capture: capture,
            microphone: microphone,
            prepareAudio: { box.audioReady },
            isInForeground: { box.foreground },
            recordsByDefault: { box.recordsByDefault }
        )
    }

    @Test("接通时开着默认录音就自动开始，文件名是通话 ID；关着时不录")
    func autoStart() async {
        let recorder = makeRecorder()
        await recorder.callDidConnect(callID: callID)
        #expect(recorder.state == .idle)
        #expect(capture.calls.isEmpty)

        box.recordsByDefault = true
        await recorder.callDidConnect(callID: callID)
        #expect(recorder.state == .recording)
        #expect(recorder.isOn(for: callID))
        #expect(capture.calls == [.begin(store.directory.appending(path: "\(callID).recording.m4a"))])
    }

    @Test("通话中暂停再继续：写的是同一个文件；结束时收尾并出现在录音列表里")
    func pauseResumeSameFile() async {
        let recorder = makeRecorder()
        await recorder.start(callID: callID)
        recorder.pause()
        #expect(recorder.state == .paused)
        #expect(!recorder.isOn)
        await recorder.start(callID: callID)
        #expect(recorder.state == .recording)
        #expect(capture.beginCount == 1)
        #expect(capture.calls.suffix(2) == [.pause, .resume])

        #expect(!store.contains(callID), "收尾之前列表里不出现")
        recorder.finish()
        #expect(capture.calls.last == .end)
        #expect(recorder.state == .idle)
        #expect(recorder.callID == nil)
        #expect(store.contains(callID))
        #expect(store.totalBytes == 100)
    }

    @Test("暂停之后直到结束都没再开：照样收尾落盘")
    func finishWhilePaused() async {
        let recorder = makeRecorder()
        await recorder.start(callID: callID)
        recorder.pause()
        recorder.finish()
        #expect(capture.calls.last == .end)
        #expect(store.contains(callID))
    }

    @Test("没开始录就结束：不碰采集，不留文件")
    func finishWithoutRecording() {
        let recorder = makeRecorder()
        recorder.finish()
        #expect(capture.calls.isEmpty)
        #expect(store.count == 0)
    }

    @Test("换了一通：上一通先收尾，新的一通另开文件")
    func newCallFinishesPrevious() async {
        let recorder = makeRecorder()
        await recorder.start(callID: callID)
        let other = "0f6c1d2e-0000-4000-8000-000000000001"
        await recorder.start(callID: other)
        #expect(recorder.callID == other)
        #expect(capture.beginCount == 2)
        #expect(store.contains(callID))
    }

    @Test("麦克风被拒绝：不录，给出原因")
    func microphoneDenied() async {
        let recorder = makeRecorder(FakeMicrophone(.denied))
        let failure = await recorder.start(callID: callID)
        #expect(failure == .microphoneDenied)
        #expect(recorder.lastFailure == .microphoneDenied)
        #expect(recorder.state == .idle)
        #expect(capture.calls.isEmpty)
    }

    @Test("权限未决定、在前台：先请求，同意后开始")
    func requestsPermissionInForeground() async {
        let microphone = FakeMicrophone(.undetermined)
        microphone.holdsRequest = true
        let recorder = makeRecorder(microphone)
        let task = Task { await recorder.start(callID: callID) }
        await Task.settle()
        #expect(recorder.state == .waitingForPermission)
        #expect(recorder.isOn, "等权限时界面上已经算在录")
        microphone.answer()
        #expect(await task.value == nil)
        #expect(recorder.state == .recording)
        #expect(microphone.requestCount == 1)
    }

    @Test("权限未决定、在前台：用户拒绝")
    func permissionRequestDenied() async {
        let microphone = FakeMicrophone(.undetermined)
        microphone.grantsOnRequest = false
        let recorder = makeRecorder(microphone)
        #expect(await recorder.start(callID: callID) == .microphoneDenied)
        #expect(recorder.state == .idle)
        #expect(capture.calls.isEmpty)
    }

    @Test("请求权限期间电话结束了：回来后不再开始")
    func callEndsWhileAskingPermission() async {
        let microphone = FakeMicrophone(.undetermined)
        microphone.holdsRequest = true
        let recorder = makeRecorder(microphone)
        let task = Task { await recorder.start(callID: callID) }
        await Task.settle()
        recorder.finish()
        microphone.answer()
        _ = await task.value
        #expect(recorder.state == .idle)
        #expect(capture.calls.isEmpty)
    }

    @Test("权限未决定、在后台（锁屏接听）：放弃这通的自动录音，不弹请求")
    func undeterminedInBackground() async {
        box.foreground = false
        box.recordsByDefault = true
        let microphone = FakeMicrophone(.undetermined)
        let recorder = makeRecorder(microphone)
        await recorder.callDidConnect(callID: callID)
        #expect(microphone.requestCount == 0)
        #expect(recorder.state == .idle)
        #expect(recorder.lastFailure == nil)
        #expect(capture.calls.isEmpty)
    }

    @Test("音频会话还没激活：先记着，激活后才真正开始")
    func waitsForAudioSession() async {
        box.audioReady = false
        let recorder = makeRecorder()
        #expect(await recorder.start(callID: callID) == nil)
        #expect(recorder.state == .waitingForAudio)
        #expect(recorder.isOn)
        #expect(capture.calls.isEmpty)

        box.audioReady = true
        recorder.audioSessionDidChange(isActive: true)
        #expect(recorder.state == .recording)
        #expect(capture.beginCount == 1)
    }

    @Test("等音频会话时用户又点了暂停：激活后不开始")
    func pausedWhileWaitingForAudio() async {
        box.audioReady = false
        let recorder = makeRecorder()
        await recorder.start(callID: callID)
        recorder.pause()
        #expect(recorder.state == .idle)
        box.audioReady = true
        recorder.audioSessionDidChange(isActive: true)
        #expect(capture.calls.isEmpty)
    }

    @Test("会话中途失效：暂停；重新激活后接着写同一个文件")
    func sessionInterruption() async {
        let recorder = makeRecorder()
        await recorder.start(callID: callID)
        box.audioReady = false
        recorder.audioSessionDidChange(isActive: false)
        #expect(recorder.state == .waitingForAudio)
        #expect(capture.calls.last == .pause)

        box.audioReady = true
        recorder.audioSessionDidChange(isActive: true)
        #expect(recorder.state == .recording)
        #expect(capture.calls.last == .resume)
        #expect(capture.beginCount == 1)
    }

    @Test("用户暂停后会话失效再激活：保持暂停")
    func pausedStaysPausedAcrossActivation() async {
        let recorder = makeRecorder()
        await recorder.start(callID: callID)
        recorder.pause()
        recorder.audioSessionDidChange(isActive: false)
        recorder.audioSessionDidChange(isActive: true)
        #expect(recorder.state == .paused)
        #expect(capture.calls.last == .pause)
    }

    @Test("收尾在后台做：状态当场回到空闲，收尾完成后才出现在列表里")
    func finishCompletesLater() async {
        capture.holdsEnd = true
        let recorder = makeRecorder()
        await recorder.start(callID: callID)
        recorder.finish()
        #expect(recorder.state == .idle)
        #expect(recorder.callID == nil)
        #expect(!store.contains(callID))
        capture.completeEnd()
        #expect(store.contains(callID))
    }

    @Test("收尾时没录成（一路声音都没收到）：不出现在列表里，也不留半成品")
    func finishWithoutAudio() async {
        capture.failsToSave = true
        let recorder = makeRecorder()
        await recorder.start(callID: callID)
        recorder.finish()
        #expect(!store.contains(callID))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test("采集开不起来：给出原因，不留空文件")
    func captureFails() async {
        capture.beginError = FakeFailure()
        let recorder = makeRecorder()
        #expect(await recorder.start(callID: callID) == .couldNotStart)
        #expect(recorder.state == .idle)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []
        #expect(leftovers.isEmpty)
    }
}
