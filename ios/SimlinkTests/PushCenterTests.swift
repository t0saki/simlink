import Foundation
import SimlinkCalls
import SimlinkCore
import Testing
@testable import Simlink

/// 记录上报内容；可以让下一次上报失败，或卡住等测试放行。
private final class ReportRecorder {
    private(set) var infos: [DeviceInfo] = []
    var nextError: (any Error)?
    private var gate: CheckedContinuation<Void, Never>?
    var holdsNext = false

    var isHolding: Bool { gate != nil }

    func release() {
        gate?.resume()
        gate = nil
    }

    func report(_ info: DeviceInfo) async throws {
        infos.append(info)
        if holdsNext {
            holdsNext = false
            await withCheckedContinuation { gate = $0 }
        }
        if let error = nextError {
            nextError = nil
            throw error
        }
    }
}

@MainActor
@Suite("推送 token 上报")
struct PushCenterTests {
    let voip = Data([0xab, 0x01, 0xff])
    let apns = Data([0x0c, 0xd0])

    func makeCenter(supported: Bool = true) -> PushCenter {
        PushCenter(environment: .sandbox, bundleID: "app.simlink", isSupported: supported)
    }

    func settle() async {
        for _ in 0..<200 { await Task.yield() }
    }

    func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("等待的条件没有成立", sourceLocation: sourceLocation)
    }

    @Test("token 比会话先到：有会话后一次报齐，十六进制小写，带 push_env 和 bundle_id")
    func tokensBeforeSession() async {
        let center = makeCenter()
        let recorder = ReportRecorder()
        center.updateVoIPToken(voip)
        center.updateAPNsToken(apns)
        #expect(center.voipRegistration == .inactive)

        center.attach { try await recorder.report($0) }
        await until { center.voipRegistration == .registered }
        #expect(recorder.infos == [DeviceInfo(
            apnsToken: "0cd0", voipToken: "ab01ff", pushEnvironment: .sandbox, bundleID: "app.simlink")])
    }

    @Test("只上报变了的字段；同样的 token 不重复上报")
    func onlyChangedFields() async {
        let center = makeCenter()
        let recorder = ReportRecorder()
        center.attach { try await recorder.report($0) }
        #expect(center.voipRegistration == .waitingForToken)
        center.updateVoIPToken(voip)
        await until { center.voipRegistration == .registered }
        center.updateVoIPToken(voip)
        center.updateAPNsToken(apns)
        await until { recorder.infos.count == 2 }
        await settle()
        #expect(recorder.infos.count == 2)
        #expect(recorder.infos[1].voipToken == nil)
        #expect(recorder.infos[1].apnsToken == "0cd0")
    }

    @Test("上报失败：显示失败，回到前台重试成功")
    func failureThenRetry() async {
        let center = makeCenter()
        let recorder = ReportRecorder()
        recorder.nextError = GatewayError.transport("offline")
        center.updateVoIPToken(voip)
        center.attach { try await recorder.report($0) }
        await until { if case .failed = center.voipRegistration { true } else { false } }

        center.retryIfNeeded()
        await until { center.voipRegistration == .registered }
        #expect(recorder.infos.count == 2)
        #expect(recorder.infos.allSatisfy { $0.voipToken == "ab01ff" })
    }

    @Test("上报途中 token 又变了：这次完了再报一次新的")
    func changeWhileReporting() async {
        let center = makeCenter()
        let recorder = ReportRecorder()
        recorder.holdsNext = true
        center.updateVoIPToken(voip)
        center.attach { try await recorder.report($0) }
        await until { recorder.isHolding }
        center.updateVoIPToken(Data([0x01]))
        recorder.release()
        await until { recorder.infos.count == 2 }
        await until { center.voipRegistration == .registered }
        #expect(recorder.infos.map(\.voipToken) == ["ab01ff", "01"])
    }

    @Test("解除配对后不再上报；重新配对后对新网关重新报一次")
    func detachAndReattach() async {
        let center = makeCenter()
        let first = ReportRecorder()
        center.updateVoIPToken(voip)
        center.attach { try await first.report($0) }
        await until { center.voipRegistration == .registered }

        center.detach()
        #expect(center.voipRegistration == .inactive)
        center.updateAPNsToken(apns)
        await settle()
        #expect(first.infos.count == 1)

        let second = ReportRecorder()
        center.attach { try await second.report($0) }
        await until { center.voipRegistration == .registered }
        #expect(second.infos == [DeviceInfo(
            apnsToken: "0cd0", voipToken: "ab01ff", pushEnvironment: .sandbox, bundleID: "app.simlink")])
    }

    @Test("回到前台：刚报过不重报；隔久了把两个 token 都重报一遍")
    func refreshOnForeground() async {
        var clock = Date(timeIntervalSince1970: 1_000)
        let center = PushCenter(
            environment: .sandbox, bundleID: "app.simlink", isSupported: true,
            refreshInterval: 600, now: { clock })
        let recorder = ReportRecorder()
        center.updateVoIPToken(voip)
        center.updateAPNsToken(apns)
        center.attach { try await recorder.report($0) }
        await until { center.voipRegistration == .registered }
        #expect(recorder.infos.count == 1)

        clock += 599
        center.retryIfNeeded()
        await settle()
        #expect(recorder.infos.count == 1)

        clock += 1
        center.retryIfNeeded()
        await until { recorder.infos.count == 2 }
        #expect(recorder.infos[1] == DeviceInfo(
            apnsToken: "0cd0", voipToken: "ab01ff", pushEnvironment: .sandbox, bundleID: "app.simlink"))

        // 刚重报过，间隔重新计。
        await settle()
        center.retryIfNeeded()
        await settle()
        #expect(recorder.infos.count == 2)
    }

    @Test("重报失败：状态仍是已注册（网关多半还留着），下次回前台再试")
    func refreshFailureKeepsRegistered() async {
        var clock = Date(timeIntervalSince1970: 1_000)
        let center = PushCenter(
            environment: .sandbox, bundleID: "app.simlink", isSupported: true,
            refreshInterval: 600, now: { clock })
        let recorder = ReportRecorder()
        center.updateVoIPToken(voip)
        center.attach { try await recorder.report($0) }
        await until { center.voipRegistration == .registered }

        clock += 600
        recorder.nextError = GatewayError.transport("offline")
        center.retryIfNeeded()
        await until { recorder.infos.count == 2 }
        await settle()
        #expect(center.voipRegistration == .registered)

        center.retryIfNeeded()
        await until { recorder.infos.count == 3 }
        #expect(center.voipRegistration == .registered)
    }

    @Test("模拟器上 PushKit 不可用")
    func unsupported() {
        let center = makeCenter(supported: false)
        center.attach { _ in }
        #expect(center.voipRegistration == .unsupported)
    }
}

@MainActor
@Suite("VoIP 推送与系统回拨的 app 状态")
struct PushAppStateTests {
    @Test("推送到达时的状态：未配对、凭据读不出")
    func readiness() async {
        let unpaired = AppModel(credentialStore: StubStore(.success(nil)), debugLinksEnabled: false)
        unpaired.loadCredentialsIfNeeded()
        #expect(unpaired.voipPushReadiness == .notPaired)

        let locked = AppModel(credentialStore: StubStore(.failure(.keychain(status: -25308))), debugLinksEnabled: false)
        #expect(locked.voipPushReadiness == .unavailable, "还没读凭据时也按读不出处理")
        locked.loadCredentialsIfNeeded()
        #expect(locked.voipPushReadiness == .unavailable)
    }

    @Test("凭据只读一次：进程启动时读过，界面出现时不再读")
    func loadsOnce() async {
        let store = StubStore(.success(nil))
        let app = AppModel(credentialStore: store, debugLinksEnabled: false)
        app.loadCredentialsIfNeeded()
        await app.start()
        #expect(store.loadCount == 1)
    }

    @Test("从系统回拨但还没配对：只提示，不崩")
    func startCallWithoutSession() {
        let app = AppModel(credentialStore: StubStore(.success(nil)), debugLinksEnabled: false)
        app.loadCredentialsIfNeeded()
        app.handleStartCall(number: "13800138000")
        #expect(app.notice?.title == "还没有配对")

        let locked = AppModel(credentialStore: StubStore(.failure(.keychain(status: -25308))), debugLinksEnabled: false)
        locked.loadCredentialsIfNeeded()
        locked.handleStartCall(number: "13800138000")
        #expect(locked.notice?.title == "暂时无法呼叫")
    }

    @Test("不带通话意图的 activity 取不到号码")
    func activityWithoutIntent() {
        #expect(StartCallActivity.number(from: NSUserActivity(activityType: "INStartCallIntent")) == nil)
    }
}

private final class StubStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private let result: Result<Credentials?, CredentialStoreError>
    private var _loadCount = 0

    init(_ result: Result<Credentials?, CredentialStoreError>) {
        self.result = result
    }

    var loadCount: Int { lock.withLock { _loadCount } }

    func load() throws -> Credentials? {
        try lock.withLock {
            _loadCount += 1
            return try result.get()
        }
    }

    func save(_ credentials: Credentials) throws {}
    func clear() throws {}
}
