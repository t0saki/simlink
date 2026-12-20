import AVFAudio
import Foundation
@testable import Simlink

@MainActor
final class FakeCapture: AudioCapturing {
    enum Call: Hashable {
        case begin(URL)
        case pause
        case resume
        case end
    }

    private(set) var calls: [Call] = []
    var beginError: (any Error)?
    /// 和 AVAudioRecorder 一样，开始时就在目标位置建出文件。
    var writesFile = true

    func begin(url: URL) throws {
        calls.append(.begin(url))
        if writesFile { FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0, count: 100)) }
        if let beginError { throw beginError }
    }

    func pause() { calls.append(.pause) }
    func resume() throws { calls.append(.resume) }
    func end() { calls.append(.end) }

    var beginCount: Int { calls.filter { if case .begin = $0 { true } else { false } }.count }
}

@MainActor
final class FakeMicrophone: MicrophoneAccess {
    var status: MicrophoneStatus
    /// 请求时用户的选择。
    var grantsOnRequest = true
    private(set) var requestCount = 0
    /// 设置后请求会停在这里，直到 `answer()`。
    private var pending: CheckedContinuation<Void, Never>?
    var holdsRequest = false

    init(_ status: MicrophoneStatus) {
        self.status = status
    }

    func refresh() {}

    func request() async -> Bool {
        requestCount += 1
        if holdsRequest {
            await withCheckedContinuation { pending = $0 }
        }
        status = grantsOnRequest ? .granted : .denied
        return grantsOnRequest
    }

    func answer() {
        pending?.resume()
        pending = nil
    }

    var isWaiting: Bool { pending != nil }
}

@MainActor
final class FakeAudioBackend: AudioSessionBackend {
    var onRouteChange: (@MainActor () -> Void)?
    var isPlayAndRecord = false
    var outputPorts: [AVAudioSession.Port] = [.builtInReceiver]
    private(set) var overrides: [Bool] = []
    private(set) var activeHistory: [Bool] = []
    var overrideError: (any Error)?

    func configureForCall() throws { isPlayAndRecord = true }
    func configureForPlayback() throws { isPlayAndRecord = false }
    func setActive(_ active: Bool) throws { activeHistory.append(active) }

    func overrideSpeaker(_ on: Bool) throws {
        if let overrideError { throw overrideError }
        overrides.append(on)
    }

    /// 模拟系统发来路由变化通知。
    func changeRoute(to outputs: [AVAudioSession.Port]) {
        outputPorts = outputs
        onRouteChange?()
    }
}

struct FakeFailure: Error {}

enum TestDirectory {
    static func make() -> URL {
        URL.temporaryDirectory.appending(path: "simlink-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }
}

extension Task where Success == Never, Failure == Never {
    /// 让已排队的主线程任务跑完。
    @MainActor
    static func settle() async {
        for _ in 0..<200 { await Task.yield() }
    }
}
