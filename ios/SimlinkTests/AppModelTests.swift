import Foundation
import SimlinkCore
import Testing
@testable import Simlink

nonisolated private let mockLink = PairingLink(baseURL: URL(string: "http://127.0.0.1:9")!, code: "code-a")
nonisolated private let otherLink = PairingLink(baseURL: URL(string: "http://127.0.0.1:9")!, code: "code-b")
nonisolated private let sampleCredentials = Credentials(
    baseURL: URL(string: "http://127.0.0.1:9")!, deviceID: "dev_1", token: "t", pushKey: "k")

/// 按脚本返回结果的凭据存储，记录调用。
private final class ScriptedCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var _loadResult: Result<Credentials?, CredentialStoreError>
    private var _saveError: CredentialStoreError?
    private var _clearCount = 0
    private var _saved: [Credentials] = []

    init(load: Result<Credentials?, CredentialStoreError> = .success(nil), saveError: CredentialStoreError? = nil) {
        _loadResult = load
        _saveError = saveError
    }

    var loadResult: Result<Credentials?, CredentialStoreError> {
        get { lock.withLock { _loadResult } }
        set { lock.withLock { _loadResult = newValue } }
    }
    var clearCount: Int { lock.withLock { _clearCount } }
    var saved: [Credentials] { lock.withLock { _saved } }

    func load() throws -> Credentials? { try lock.withLock { try _loadResult.get() } }

    func save(_ credentials: Credentials) throws {
        try lock.withLock {
            if let _saveError { throw _saveError }
            _saved.append(credentials)
        }
    }

    func clear() throws { lock.withLock { _clearCount += 1 } }
}

/// 卡住的配对请求：测试决定什么时候放行、放行成什么结果。
private actor PairingGate {
    private(set) var calls = 0
    private var continuation: CheckedContinuation<Credentials, any Error>?

    func pair() async throws -> Credentials {
        calls += 1
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    var isWaiting: Bool { continuation != nil }

    func fail() {
        continuation?.resume(throwing: GatewayError.transport("测试结束"))
        continuation = nil
    }
}

private actor Recorder {
    private(set) var revoked: [Credentials] = []
    func revoke(_ credentials: Credentials) { revoked.append(credentials) }
}

@MainActor
@Suite("AppModel")
struct AppModelTests {
    init() {
        // 提示文案按中文原文断言：固定成简体中文，不受跑测试的模拟器语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    // MARK: spec-1 调试深链开关

    @Test func debugLinkGateTruthTable() {
        #expect(DebugLinkGate.isEnabled(isDebugBuild: true, isSimulator: true, launchFlag: false))
        #expect(DebugLinkGate.isEnabled(isDebugBuild: true, isSimulator: false, launchFlag: true))
        // 真机上的 Debug 包默认关。
        #expect(!DebugLinkGate.isEnabled(isDebugBuild: true, isSimulator: false, launchFlag: false))
        #expect(!DebugLinkGate.isEnabled(isDebugBuild: false, isSimulator: true, launchFlag: true))
    }

    @Test func debugLinksAreIgnoredWhenGateIsOff() async {
        let app = AppModel(credentialStore: ScriptedCredentialStore(), debugLinksEnabled: false)
        await app.start()
        app.handleOpenURL(URL(string: "simlink://debug/tab/calls")!)
        app.handleOpenURL(URL(string: "simlink://debug/send?peer=10086&body=x")!)
        app.handleOpenURL(URL(string: "simlink://debug/unpair")!)
        #expect(app.navigation.selectedTab == .messages)
        // 静默忽略，不弹"无法打开链接"。
        #expect(app.notice == nil)
    }

    @Test func debugLinksWorkWhenGateIsOn() async {
        let app = AppModel(credentialStore: ScriptedCredentialStore(), debugLinksEnabled: true)
        app.handleOpenURL(URL(string: "simlink://debug/tab/calls")!)
        #expect(app.navigation.selectedTab == .calls)
    }

    // MARK: app-1 配对重入

    @Test func pairingIgnoresNewLinksAndRepeatTapsWhileInProgress() async {
        let gate = PairingGate()
        let app = AppModel(
            credentialStore: ScriptedCredentialStore(), debugLinksEnabled: false,
            pairer: { _, _ in try await gate.pair() })
        await app.start()
        app.showPairingConfirmation(mockLink)

        let first = Task { await app.pair(link: mockLink) }
        while await !gate.isWaiting { await Task.yield() }
        #expect(app.pairingPhase == .pairing)

        app.showPairingConfirmation(otherLink)
        #expect(!app.preparePairing(from: "simlink://pair?u=aHR0cDovLzEyNy4wLjAuMTo5&c=code-c"))
        app.handleOpenURL(URL(string: "simlink://pair?u=aHR0cDovLzEyNy4wLjAuMTo5&c=code-d")!)
        #expect(app.pendingPairLink == mockLink)
        #expect(app.pairingPhase == .pairing)
        #expect(app.notice?.title == "正在配对")

        await app.pair(link: otherLink)
        #expect(await gate.calls == 1)

        await gate.fail()
        await first.value
        guard case .failed = app.pairingPhase else {
            Issue.record("配对失败后应能重试，实际 \(app.pairingPhase)")
            return
        }
    }

    // MARK: app-6 凭据读写失败

    @Test func saveFailureRevokesDeviceAndAsksForNewCode() async {
        let store = ScriptedCredentialStore(saveError: .keychain(status: -34018))
        let recorder = Recorder()
        let app = AppModel(
            credentialStore: store, debugLinksEnabled: false,
            pairer: { _, _ in sampleCredentials },
            revoker: { await recorder.revoke($0) })
        await app.start()
        await app.pair(link: mockLink)

        guard case .needsNewCode = app.pairingPhase else {
            Issue.record("应提示重新生成二维码，实际 \(app.pairingPhase)")
            return
        }
        #expect(await recorder.revoked == [sampleCredentials])
        #expect(!app.isPaired)
    }

    @Test func transientKeychainErrorKeepsCredentials() async {
        let store = ScriptedCredentialStore(load: .failure(.keychain(status: -25308)))
        let app = AppModel(credentialStore: store, debugLinksEnabled: false)
        await app.start()
        guard case .credentialsUnavailable = app.state else {
            Issue.record("暂时性错误不该进配对页，实际 \(app.state)")
            return
        }
        #expect(store.clearCount == 0)

        // 解锁后重试成功（这里用"没有凭据"代替，避免打开真实的会话）。
        store.loadResult = .success(nil)
        app.retryLoadingCredentials()
        guard case .unpaired = app.state else {
            Issue.record("重试后应读到结果，实际 \(app.state)")
            return
        }
    }

    @Test("重启后未解锁时读不出凭据，解锁后确认没配对：通知 notPaired，好关掉 VoIP 注册")
    func retryFindsNotPairedNotifies() async {
        let store = ScriptedCredentialStore(load: .failure(.keychain(status: -25308)))
        let app = AppModel(credentialStore: store, debugLinksEnabled: false)
        var changes: [String] = []
        app.onSessionChange = { change in
            switch change {
            case .restored: changes.append("restored")
            case .paired: changes.append("paired")
            case .ended: changes.append("ended")
            case .notPaired: changes.append("notPaired")
            }
        }
        app.loadCredentialsIfNeeded()
        #expect(changes.isEmpty)
        store.loadResult = .success(nil)
        app.retryLoadingCredentials()
        #expect(changes == ["notPaired"])

        let corrupt = AppModel(credentialStore: ScriptedCredentialStore(load: .failure(.corruptData)), debugLinksEnabled: false)
        var corruptChanges = 0
        corrupt.onSessionChange = { if case .notPaired = $0 { corruptChanges += 1 } }
        corrupt.loadCredentialsIfNeeded()
        #expect(corruptChanges == 1)
    }

    @Test func corruptCredentialsAreCleared() async {
        let store = ScriptedCredentialStore(load: .failure(.corruptData))
        let app = AppModel(credentialStore: store, debugLinksEnabled: false)
        await app.start()
        guard case .unpaired = app.state else {
            Issue.record("损坏的凭据应清掉重新配对，实际 \(app.state)")
            return
        }
        #expect(store.clearCount == 1)
    }

    // MARK: 与通知服务扩展共享的推送密钥

    @Test("单元测试宿主不碰真实 Keychain")
    func noSharedKeychainInTestHost() {
        #expect(AppModel.makePushKeyStore() == nil)
    }

    @Test("把凭据里的 push_key 写进共享条目，重复写幂等；没有凭据时删掉")
    func mirrorPushKey() throws {
        let keys = InMemoryPushKeyStore()
        AppModel.mirrorPushKey(sampleCredentials, into: keys)
        AppModel.mirrorPushKey(sampleCredentials, into: keys)
        #expect(try keys.load() == sampleCredentials.pushKey)
        AppModel.mirrorPushKey(nil, into: keys)
        #expect(try keys.load() == nil)
    }

    @Test("确认没配对、凭据损坏时删掉共享密钥；暂时读不出凭据时不动")
    func sharedPushKeyFollowsPairingState() throws {
        let keys = InMemoryPushKeyStore("stale")
        let store = ScriptedCredentialStore(load: .failure(.keychain(status: -25308)))
        let app = AppModel(credentialStore: store, pushKeyStore: keys, debugLinksEnabled: false)
        app.loadCredentialsIfNeeded()
        #expect(try keys.load() == "stale", "重启后没解锁：凭据还在，扩展解锁后还要用")
        store.loadResult = .success(nil)
        app.retryLoadingCredentials()
        #expect(try keys.load() == nil)

        let corruptKeys = InMemoryPushKeyStore("stale")
        let corrupt = AppModel(
            credentialStore: ScriptedCredentialStore(load: .failure(.corruptData)), pushKeyStore: corruptKeys,
            debugLinksEnabled: false)
        corrupt.loadCredentialsIfNeeded()
        #expect(try corruptKeys.load() == nil)
    }

    @Test("凭据没存进钥匙串时不写共享密钥")
    func saveFailureDoesNotShareKey() async throws {
        let keys = InMemoryPushKeyStore()
        let app = AppModel(
            credentialStore: ScriptedCredentialStore(saveError: .keychain(status: -34018)), pushKeyStore: keys,
            debugLinksEnabled: false, pairer: { _, _ in sampleCredentials }, revoker: { _ in })
        await app.start()
        await app.pair(link: mockLink)
        #expect(try keys.load() == nil)
    }

    // MARK: app-5 按设备存的号码列表

    @Test func resetRemovesDraftOnlyPeersFromDefaults() throws {
        let suite = "simlink.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = MessagesUIState(defaults: defaults)
        ui.bind(deviceID: "dev_1")
        ui.rememberDraftOnly("+8613800138000")
        #expect(defaults.dictionary(forKey: "messages.draftOnlyPeers") != nil)

        ui.reset()
        #expect(defaults.dictionary(forKey: "messages.draftOnlyPeers") == nil)
        #expect(ui.draftOnlyPeers.isEmpty)
    }
}
