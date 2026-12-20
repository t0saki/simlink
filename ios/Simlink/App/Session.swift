import Foundation
import Observation
import SimlinkCalls
import SimlinkCore
import SimlinkStore
import UIKit
import os

/// 一次配对期间的全部对象。配对成功（或启动时读到凭据）时创建，解除配对时丢弃。
///
/// 界面通过 `@Environment(Session.self)` 拿到它：读这里的可观察属性，
/// 数据列表直接用 `database.observe*`，写操作走 `messages` / `calls`。
@MainActor
@Observable
final class Session {
    let credentials: Credentials
    let client: HTTPGatewayClient
    let events: GatewayEventStream
    let database: AppDatabase
    let sync: SyncEngine
    let messages: MessageService
    let calls: CallManager
    let drafts: DraftStore
    /// 通话音频会话：类别、扬声器、输出路由。
    let audio: CallAudioSession
    let recordings: RecordingStore
    let recorder: CallRecorder
    let microphone: any MicrophoneAccess

    // MARK: 可观察状态

    /// 缓存的网关状态（含模块状态）；从没取到过为 nil。
    private(set) var gatewayStatus: GatewayStatus?
    /// 缓存的网关配置（SIP 密码已置空）；从没取到过为 nil。
    private(set) var gatewayConfig: GatewayConfig?
    private(set) var syncState: SyncEngine.State = .idle(lastSuccess: nil)
    private(set) var connectionState: GatewayEventStream.ConnectionState = .stopped
    private(set) var unreadMessageCount = 0
    private(set) var unseenMissedCallCount = 0
    /// 设置页"刷新"进行中。
    private(set) var isRefreshingInfo = false
    /// 最近一次手动刷新状态失败的原因；成功后清空。
    private(set) var lastRefreshError: String?

    /// token 被网关拒绝时调用一次。由 `AppModel` 设置。
    @ObservationIgnored var onUnauthorized: (@MainActor () -> Void)?
    /// 图标角标该显示的数变了时调用。网关推送只在来消息时带 badge，读掉之后要靠这里把角标降下来。
    @ObservationIgnored var onBadgeCountChange: (@MainActor (Int) -> Void)? {
        didSet { lastBadgeCount = nil; updateBadge() }
    }
    @ObservationIgnored private var lastBadgeCount: Int?
    /// 两个计数都从库里读到过才算数：否则会先把推送设好的角标清成 0。
    @ObservationIgnored private var didLoadUnreadCount = false
    @ObservationIgnored private var didLoadMissedCount = false

    @ObservationIgnored private var observers: [Task<Void, Never>] = []
    @ObservationIgnored private let modem = ModemAvailability()
    @ObservationIgnored private(set) var isForeground = false
    @ObservationIgnored private var didReportUnauthorized = false
    @ObservationIgnored private var isShutDown = false
    /// 会话自己发起的后台任务（同步、刷新、恢复发件、上报设备）。shutdown 时取消并等它们结束。
    @ObservationIgnored private var work: [UUID: Task<Void, Never>] = [:]
    /// 最近看到的、已接通的那通。只在它变化时触发自动录音，免得暂停后又被自动开起来。
    @ObservationIgnored private var connectedCallID: String?
    /// 正在进行的 `performInBackground` 个数。不为 0 时后台收尾不挂起数据库，等最后一件做完再挂。
    @ObservationIgnored private var backgroundOperations = 0

    // MARK: - 创建

    /// 打开文件库并创建会话。库打不开时退回内存库（只丢离线缓存，功能照常）。
    /// - Parameter systemUI: 真机上是全进程共用的 CallKit 适配器，模拟器上是 app 内界面。
    static func open(
        credentials: Credentials,
        systemUI: any SystemCallUI = InAppCallUI(),
        audio: CallAudioDependencies = .live()
    ) -> Session {
        let database: AppDatabase
        do {
            database = try AppDatabase(path: databaseURL.path)
        } catch {
            AppLog.session.error("打开数据库失败，改用内存库：\(String(describing: error), privacy: .public)")
            // 内存库不会失败；真失败说明进程状态已经坏了。
            database = try! AppDatabase.inMemory()
        }
        return Session(credentials: credentials, database: database, systemUI: systemUI, audio: audio)
    }

    /// 放 Application Support：不进"文件"app。凭据是 ThisDeviceOnly，换机恢复后会要求重新配对并清库。
    static var databaseURL: URL {
        URL.applicationSupportDirectory.appending(path: "Simlink", directoryHint: .isDirectory)
            .appending(path: "simlink.sqlite")
    }

    /// - Parameter audio: 单元测试传假的，不碰真实的音频会话和麦克风。
    init(
        credentials: Credentials,
        database: AppDatabase,
        systemUI: any SystemCallUI = InAppCallUI(),
        audio dependencies: CallAudioDependencies = .live()
    ) {
        self.credentials = credentials
        self.database = database
        let client = HTTPGatewayClient(credentials: credentials)
        let events = GatewayEventStream(credentials: credentials)
        self.client = client
        self.events = events
        sync = SyncEngine(client: client, events: events, database: database)
        messages = MessageService(client: client, database: database)
        drafts = DraftStore(database: database)

        let audio = CallAudioSession(backend: dependencies.backend, managesActivation: dependencies.managesActivation)
        let recordings = RecordingStore(directory: dependencies.recordingsDirectory)
        let recorder = CallRecorder(
            store: recordings,
            capture: dependencies.capture,
            microphone: dependencies.microphone,
            prepareAudio: { [weak audio] in audio?.prepareForCapture() ?? false },
            isInForeground: dependencies.isInForeground,
            recordsByDefault: dependencies.recordsByDefault
        )
        self.audio = audio
        self.recordings = recordings
        self.recorder = recorder
        microphone = dependencies.microphone

        let modem = modem
        let calls = CallManager(
            client: client,
            events: events,
            transport: Self.makeCallTransport(client: client, events: events),
            systemUI: systemUI,
            audioRoute: audio,
            availability: { modem.availability }
        )
        self.calls = calls
        audio.onSpeakerRouteChange = { [weak calls] isOn in calls?.audioRouteDidChange(isSpeakerOn: isOn) }
        audio.onActivationChange = { [weak recorder] isActive in recorder?.audioSessionDidChange(isActive: isActive) }
        calls.onCallEnded = { [weak self] call in self?.callDidEnd(call) }
        startObserving()
        observeLiveCall()
        observeCurrentCall()
    }

    /// 接真实 SIP 栈（linphone）时替换这里；这一轮用 mock 的假信令通道。
    private static func makeCallTransport(client: HTTPGatewayClient, events: GatewayEventStream) -> any CallTransport {
        SimulatedCallTransport(signaling: client, events: events)
    }

    // MARK: - 便捷属性

    /// 设置页显示的网关地址。
    var gatewayHost: String { credentials.baseURL.displayHost }

    var modemStatus: ModemStatus? { gatewayStatus?.modem }

    /// 本机（SIM 卡）号码；还没拿到配置时为 nil。
    var simNumber: PeerID? {
        guard let number = gatewayConfig?.sim.number, !number.isEmpty else { return nil }
        return number
    }

    /// 未读短信 + 没看过的未接来电，和网关推送里的 badge 同口径（docs/api.md 5.2）。
    var badgeCount: Int { unreadMessageCount + unseenMissedCallCount }

    var lastSyncDate: Date? {
        switch syncState {
        case .idle(let lastSuccess): lastSuccess
        default: nil
        }
    }

    // MARK: - 操作

    /// 立刻同步一次，返回时已追平或失败。
    func syncNow() async {
        await sync.syncNow()
    }

    /// 重新拉取网关状态和配置并落库（界面通过观察流看到结果）。
    /// 放进 `work` 里跑：解除配对时能被取消并等到结束，迟到的响应不会写回已清空的库。
    func refreshGatewayInfo() async {
        await spawn { await $0.performRefresh() }.value
    }

    private func performRefresh() async {
        isRefreshingInfo = true
        defer { isRefreshingInfo = false }
        let client = client
        do {
            async let status = client.status()
            async let config = client.config()
            let (s, c) = try await (status, config)
            guard !isShutDown else { return }
            try await database.saveGatewayStatus(s)
            try await database.saveGatewayConfig(c)
            lastRefreshError = nil
        } catch GatewayError.unauthorized {
            reportUnauthorized()
        } catch {
            lastRefreshError = ErrorText.describe(error)
        }
    }

    /// 配对成功后、进主界面前：先拉配置和状态，再做首次同步。
    func bootstrap() async {
        await refreshGatewayInfo()
        await sync.syncNow()
    }

    /// 发起去电。号码会先规范化（手输的 `138 0013 8000` → `+8613800138000`）。
    @discardableResult
    func startCall(to number: String, allowing overrides: CallStartOverrides = []) throws(CallStartError) -> CallSession {
        try calls.startOutgoing(to: PeerInput.normalize(number), allowing: overrides)
    }

    // MARK: - 前后台

    /// 回到前台：恢复数据库、连事件流、同步、恢复没发完的短信、确保 SIP 已注册。
    func enterForeground() {
        guard !isShutDown else { return }
        if isForeground {
            // 已在前台（比如从控制中心回来）：只在断线等待时催一下重连。
            if case .waitingToReconnect = events.state { events.reconnectNow() }
            return
        }
        isForeground = true
        AppDatabase.resumeAll()
        spawn { await $0.sync.start() }
        if case .waitingToReconnect = events.state {
            events.reconnectNow()
        } else {
            events.start()
        }
        spawn { session in
            await session.sync.syncNow()
            await session.reconcileCalls()
            await session.messages.resumeInterruptedSends()
        }
        spawn { session in
            do {
                try await session.calls.ensureRegistered()
            } catch {
                AppLog.session.error("SIP 注册失败：\(ErrorText.describe(error), privacy: .public)")
            }
        }
    }

    /// 进后台：没有通话时停事件流、注销 SIP、挂起数据库（避免 0xDEAD10CC）。
    /// 有通话时什么都不做，等通话结束后在 `callDidEnd` 里再收尾。
    func enterBackground() {
        guard isForeground, !isShutDown else { return }
        isForeground = false
        guard !calls.hasLiveCall else { return }
        suspendForBackground()
    }

    /// VoIP 推送把来电交给 `CallManager` 之前调用。app 在后台时事件流是停的，
    /// 而 INVITE（mock 里是事件流的 `mock.sip`）和对方挂断都要靠它送达，所以先连上。
    func prepareForIncomingCall() {
        guard !isShutDown, !isForeground else { return }
        AppDatabase.resumeAll()
        if case .waitingToReconnect = events.state {
            events.reconnectNow()
        } else {
            events.start()
        }
    }

    /// VoIP 推送处理完：没响铃（过期、重复、忙）又在后台时，把刚连上的事件流再收掉，免得挂起时还占着数据库。
    func incomingPushHandled() {
        guard !isShutDown, !isForeground, !calls.hasLiveCall else { return }
        suspendForBackground()
    }

    /// 在后台做一件要写库、联网的事（通知上的"回复"）。在前台时直接做。
    ///
    /// app 这时多半是被系统在后台叫醒的（甚至是冷启动）：数据库是挂起的，先恢复。
    /// 发短信、标已读走 HTTPS，不用事件流，所以不连它。做完后如果仍在后台、没有通话，照进后台的做法收尾挂起，
    /// 并且在返回之前就开始收尾：调用方一返回就会交还系统给的后台时间。
    ///
    /// 超过 `timeLimit` 不再等，返回 nil。`operation` 不会被取消：没做完的部分（比如发件提交）
    /// 在库挂起后写不进去，留在库里原来的状态，下次回到前台时恢复（`resumeInterruptedSends`）。
    func performInBackground<T: Sendable>(
        timeLimit: Duration, _ operation: @escaping @MainActor (Session) async -> T
    ) async -> T? {
        backgroundOperations += 1
        if !isForeground, !isShutDown { AppDatabase.resumeAll() }
        // 系统给通知操作的时间以调用方交还为界；万一 app 中途从前台退到后台，这里再要一点，到点就挂起库。
        let backgroundTask = BackgroundTask(name: "simlink.background-work") { AppDatabase.suspendAll() }
        let result = await Self.withTimeLimit(timeLimit) { [self] in await operation(self) }
        backgroundOperations -= 1
        if !isForeground, !isShutDown, backgroundOperations == 0, !calls.hasLiveCall { suspendForBackground() }
        backgroundTask.end()
        return result
    }

    /// 等 `operation` 的结果，最多等 `limit`；超时返回 nil，`operation` 接着在后台跑完。
    private static func withTimeLimit<T: Sendable>(
        _ limit: Duration, _ operation: @escaping @MainActor () async -> T
    ) async -> T? {
        let once = ResumeOnce<T?>()
        return await withCheckedContinuation { continuation in
            once.continuation = continuation
            let timer = Task {
                try? await Task.sleep(for: limit)
                once.resume(nil)
            }
            Task {
                let value = await operation()
                timer.cancel()
                once.resume(value)
            }
        }
    }

    private func suspendForBackground() {
        let backgroundTask = BackgroundTask(name: "simlink.suspend") {
            // 时间到了还没收尾完：直接挂起数据库，宁可让进行中的写失败也不能被系统杀。
            AppDatabase.suspendAll()
        }
        events.stop()
        Task {
            await drafts.flush()
            await sync.stop()
            _ = await calls.unregisterIfIdle()
            // 收尾期间又回到前台、来了电话、或者开始在后台做事（`performInBackground`）的话不能再挂起。
            if !isForeground, !calls.hasLiveCall, backgroundOperations == 0 { AppDatabase.suspendAll() }
            backgroundTask.end()
        }
    }

    /// 后台时有通话变成进行中，事件流必须连着（mock 的 INVITE、对方挂断都靠它）。
    /// VoIP 推送会先叫醒事件流，但上一通刚结束、后台收尾已经停掉事件流时，
    /// 事件流里已排着的下一通来电不经推送就进来了（真机上连续两通时遇到过）。
    private func observeLiveCall() {
        withObservationTracking {
            _ = calls.hasLiveCall
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.liveCallMayHaveChanged() }
        }
    }

    private func liveCallMayHaveChanged() {
        guard !isShutDown else { return }
        if calls.hasLiveCall {
            prepareForIncomingCall()
            audio.callDidStart()
        } else {
            // 先停录音再释放音频会话：采集还在跑时释放会失败。
            recorder.finish()
            audio.callDidEnd()
        }
        observeLiveCall()
    }

    /// 通话接通时按"默认录音"自动开始；换了一通或结束时把上一通的录音收尾。
    private func observeCurrentCall() {
        withObservationTracking {
            _ = calls.current
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.currentCallMayHaveChanged() }
        }
    }

    private func currentCallMayHaveChanged() {
        guard !isShutDown else { return }
        let call = calls.current
        let connected = call?.phase == .active ? call?.id : nil
        if connected != connectedCallID {
            connectedCallID = connected
            if let recording = recorder.callID, recording != connected { recorder.finish() }
            if let connected {
                let recorder = recorder
                Task { await recorder.callDidConnect(callID: connected) }
            }
        }
        observeCurrentCall()
    }

    private func callDidEnd(_ call: CallSession) {
        guard !isShutDown else { return }
        // 通话记录以服务端为准，结束后拉一次。
        spawn { await $0.sync.syncNow() }
        if !isForeground, !isShutDown {
            Task {
                // onCallEnded 与 hasLiveCall 清零在同一轮里，等一拍再判断。
                await Task.yield()
                if !isForeground, !calls.hasLiveCall { suspendForBackground() }
            }
        }
    }

    /// 和网关对账通话（`CallManager.reconcile`）：先用 `server_ts` 校正时钟，再交出本地库里还没结束的通话。
    private func reconcileCalls() async {
        guard !isShutDown else { return }
        let sentAt = Date()
        if let status = try? await client.status() {
            calls.serverClockOffset = CallManager.clockOffset(
                serverTimestamp: status.serverTimestamp, sentAt: sentAt, receivedAt: Date())
        }
        // 读库失败也照样核对本地通话。
        let unfinished = (try? await database.calls())?.filter { $0.result == nil } ?? []
        await calls.reconcile(unfinished: unfinished)
    }

    // MARK: - 结束

    /// 停掉所有后台活动，并等进行中的同步、发信提交、刷新都收尾。之后这个对象不再可用，也不会再写库。
    func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true
        for task in observers { task.cancel() }
        observers.removeAll()
        calls.hangUp()
        recorder.finish()
        audio.callDidEnd()
        events.stop()
        // 挂起的库上写入会失败，先恢复，让下面的收尾和之后的清库都能完成。
        AppDatabase.resumeAll()
        await drafts.close()
        await sync.shutdown()
        await messages.cancelAll()
        let pending = Array(work.values)
        work.removeAll()
        for task in pending { task.cancel() }
        for task in pending { await task.value }
        await calls.unregisterIfIdle()
    }

    /// 解除配对前挂断进行中的通话，并等网关那边确认这通已结束（最多 `timeout`）。
    /// 吊销 token 之后挂断请求会被 401 拒掉，服务端的通话就成了没人管的孤儿。
    func endCallsBeforeUnpair(timeout: Duration = .seconds(3)) async {
        guard calls.hasLiveCall else { return }
        let callID = calls.current?.id
        calls.hangUp()
        guard let callID else { return }
        let client = client
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let record = try? await client.call(id: callID), record.result != nil { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
        AppLog.session.error("解除配对前没等到网关确认通话结束")
    }

    /// 向网关报一次设备名和 app 版本（docs/api.md 2.3）。失败不影响使用，下次启动再报。
    func reportDevice() {
        let info = DeviceInfo(name: UIDevice.current.name, appVersion: Self.appVersion)
        spawn { session in
            do {
                try await session.client.updateDevice(info)
            } catch {
                AppLog.session.error("上报设备信息失败：\(ErrorText.describe(error), privacy: .public)")
            }
        }
    }

    /// "1.0 (12)"：版本号加构建号，与设置页一致。
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    /// 起一个受会话管理的任务：shutdown 时会被取消并等它结束。已 shutdown 时不再起新任务。
    @discardableResult
    private func spawn(_ operation: @escaping @MainActor (Session) async -> Void) -> Task<Void, Never> {
        guard !isShutDown else { return Task {} }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await operation(self)
            self.work[id] = nil
        }
        work[id] = task
        return task
    }

    /// 告诉网关解除配对（token 立即失效）。失败返回可读原因，本机照样解除。
    func revokeOnGateway() async -> String? {
        do {
            try await client.unpair()
            return nil
        } catch GatewayError.unauthorized {
            return nil
        } catch {
            return ErrorText.describe(error)
        }
    }

    /// 删掉本地全部数据（短信、通话记录、草稿、录音、缓存）。
    func wipeLocalData() async {
        do {
            try await database.wipe()
        } catch {
            AppLog.session.error("清空数据库失败：\(String(describing: error), privacy: .public)")
        }
        recordings.deleteAll()
    }

    // MARK: - 观察

    private func startObserving() {
        let database = database
        observe({ database.observeUnreadMessageCount() }) { session, count in
            session.unreadMessageCount = count
            session.didLoadUnreadCount = true
            session.updateBadge()
        }
        observe({ database.observeUnseenMissedCallCount() }) { session, count in
            session.unseenMissedCallCount = count
            session.didLoadMissedCount = true
            session.updateBadge()
        }
        observe({ database.observeGatewayConfig() }) { $0.gatewayConfig = $1 }
        observe({ database.observeGatewayStatus() }) { session, status in
            session.gatewayStatus = status
            session.modem.status = status?.modem
        }

        let eventStates = events.stateUpdates()
        observers.append(Task { [weak self] in
            for await state in eventStates {
                guard let self else { return }
                self.connectionState = state
                if state == .unauthorized { self.reportUnauthorized() }
                // 事件流不补发断线期间的事件：重连后同步完再对账通话。
                if state == .connected {
                    Task {
                        await self.sync.syncNow()
                        await self.reconcileCalls()
                    }
                }
            }
        })
        let syncStates = sync.stateUpdates()
        observers.append(Task { [weak self] in
            for await state in syncStates {
                guard let self else { return }
                self.syncState = state
                if state == .unauthorized { self.reportUnauthorized() }
            }
        })
    }

    /// 订阅一个数据库观察流。流因错误结束时（比如挂起期间读失败）稍后重新订阅。
    private func observe<T: Sendable>(
        _ makeStream: @escaping () -> AsyncThrowingStream<T, any Error>,
        apply: @escaping (Session, T) -> Void
    ) {
        observers.append(Task { [weak self] in
            while !Task.isCancelled {
                do {
                    for try await value in makeStream() {
                        guard let self else { return }
                        apply(self, value)
                    }
                    return
                } catch {
                    AppLog.session.error("数据库观察中断，稍后重试：\(String(describing: error), privacy: .public)")
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        })
    }

    private func updateBadge() {
        guard !isShutDown, didLoadUnreadCount, didLoadMissedCount, let onBadgeCountChange,
              badgeCount != lastBadgeCount else { return }
        lastBadgeCount = badgeCount
        onBadgeCountChange(badgeCount)
    }

    private func reportUnauthorized() {
        guard !didReportUnauthorized, !isShutDown else { return }
        didReportUnauthorized = true
        AppLog.session.notice("网关拒绝了 token，回到配对界面")
        onUnauthorized?()
    }
}

/// 去电前置判断用的模块状态。单独成一个对象，是因为 `CallManager` 的闭包要在 `Session` 初始化完成前捕获它。
@MainActor
private final class ModemAvailability {
    var status: ModemStatus?

    /// 还没拿到状态时放行，由网关返回 503 兜底。
    var availability: CallAvailability {
        status.map(CallAvailability.init) ?? .available
    }
}

/// 只 resume 一次的 continuation：超时和结果谁先到用谁。
@MainActor
private final class ResumeOnce<T: Sendable> {
    var continuation: CheckedContinuation<T, Never>?

    func resume(_ value: T) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

/// 向系统多要一点后台时间做收尾。`end()` 可重复调用。
@MainActor
private final class BackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(name: String, onExpiration: @escaping @MainActor () -> Void) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            onExpiration()
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
