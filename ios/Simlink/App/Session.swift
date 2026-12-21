import Foundation
import Observation
import SimlinkCallTransport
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
    /// 通话传输层：按网关的能力走通话通道或 mock 的假信令（`CallPath`）。
    let callTransport: CallPathTransport
    let drafts: DraftStore
    /// 通话音频会话：类别、扬声器、输出路由。
    let audio: CallAudioSession
    let recordings: RecordingStore
    let recorder: CallRecorder
    let microphone: any MicrophoneAccess

    // MARK: 可观察状态

    /// 缓存的网关状态（含模块状态）；从没取到过为 nil。
    private(set) var gatewayStatus: GatewayStatus?
    /// 缓存的网关配置；从没取到过为 nil。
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
    /// 库里缓存的网关配置已经读过一次（读到 nil 也算）。判定通话路径时据此决定要不要等。
    @ObservationIgnored private var didLoadGatewayConfig = false

    @ObservationIgnored private var observers: [Task<Void, Never>] = []
    @ObservationIgnored private let modem = ModemAvailability()
    @ObservationIgnored private(set) var isForeground = false
    /// 每次回到前台加一。后台收尾据此判断自己有没有过期：收尾期间回过前台的，不能再停同步、挂起数据库。
    @ObservationIgnored private var foregroundGeneration = 0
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

        let channel = GatewayCallTransport(credentials: credentials, fallback: client)
        let transport = CallPathTransport(
            channel: channel,
            mock: SimulatedCallTransport(signaling: client, events: events)
        )
        callTransport = transport
        let audio = CallAudioSession(backend: dependencies.backend, managesActivation: dependencies.managesActivation)
        let recordings = RecordingStore(directory: dependencies.recordingsDirectory)
        let recorder = CallRecorder(
            store: recordings,
            capture: dependencies.makeCapture(transport),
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
            transport: transport,
            systemUI: systemUI,
            audioRoute: audio,
            availability: { modem.availability }
        )
        self.calls = calls
        audio.onSpeakerRouteChange = { [weak calls] isOn in calls?.audioRouteDidChange(isSpeakerOn: isOn) }
        audio.onActivationChange = { [weak recorder] isActive in recorder?.audioSessionDidChange(isActive: isActive) }
        // app 内界面模式下自己激活的会话也经 CallManager 转给传输层，音频引擎才会启动（CallKit 模式下由 didActivate 触发）。
        audio.onManagedActivationChange = { [weak calls] isActive in calls?.audioSessionDidChange(isActive: isActive) }
        calls.onCallEnded = { [weak self] call in self?.callDidEnd(call) }
        transport.resolvePath = { [weak self] in await self?.resolveCallPath() ?? .callChannel }
        // 通话通道连不上、HTTP 接口也回 401：设备已被撤销。密封模式下事件流不会回 401，靠这里及时回到配对界面。
        channel.onCredentialsRejected = { [weak self] in self?.reportUnauthorized() }
        startObserving()
        observeLiveCall()
        observeCurrentCall()
    }

    // MARK: - 通话路径

    /// 新的一通电话走哪条路（规则见 `CallPath.resolve`）。
    ///
    /// 配置一般早就在库里（配对时先取配置再进主界面）。VoIP 推送冷启动时来电可能比库的观察流早几毫秒，
    /// 所以还没读到时最多等 1 秒；库里确实没有（配对时没取到）就现取一次。都拿不到时按真实网关处理。
    /// 密封配对不用等：mock 没有密封模式。
    private func resolveCallPath() async -> CallPath {
        if let path = CallPath.resolve(isSealed: credentials.isSealed, config: gatewayConfig) { return path }
        for _ in 0..<20 where !didLoadGatewayConfig {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if let path = CallPath.resolve(isSealed: credentials.isSealed, config: gatewayConfig) { return path }
        let client = client
        let fetched = await Self.withTimeLimit(.seconds(3)) { try? await client.config() } ?? nil
        guard let fetched, !isShutDown else { return .callChannel }
        try? await database.saveGatewayConfig(fetched)
        return CallPath.resolve(isSealed: credentials.isSealed, config: fetched) ?? .callChannel
    }

    /// 这通电话走的路；还没交给传输层的按缓存的配置推测。
    func callPath(for callID: String) -> CallPath {
        callTransport.path(for: callID)
            ?? CallPath.resolve(isSealed: credentials.isSealed, config: gatewayConfig)
            ?? .callChannel
    }

    // MARK: - 便捷属性

    /// 设置页显示的网关地址：只有主机名和端口。密封模式的根地址路径里有 phone-secret，不能显示出来（截图会泄露）。
    var gatewayHost: String { credentials.baseURL.displayHost }

    /// 这次配对是端到端加密的（配对链接带 `k`，transport.md 第 4、7 节）。
    var isEndToEndSealed: Bool { credentials.isSealed }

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

    /// 回到前台：恢复数据库、连事件流、同步、恢复没发完的短信、确认通话传输层可用、重读麦克风权限。
    func enterForeground() {
        guard !isShutDown else { return }
        if isForeground {
            // 已在前台（比如从控制中心回来）：只在断线等待时催一下重连。
            if case .waitingToReconnect = events.state { events.reconnectNow() }
            return
        }
        isForeground = true
        foregroundGeneration += 1
        // 可能刚从系统设置里改了麦克风权限回来。
        microphone.refresh()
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
                AppLog.session.error("通话传输层不可用：\(ErrorText.describe(error), privacy: .public)")
            }
        }
    }

    /// 进后台：没有通话时停事件流、注销通话传输层、挂起数据库（避免 0xDEAD10CC）。
    /// 有通话时什么都不做，等通话结束后在 `callDidEnd` 里再收尾。
    func enterBackground() {
        guard isForeground, !isShutDown else { return }
        isForeground = false
        guard !calls.hasLiveCall else { return }
        suspendForBackground()
    }

    /// VoIP 推送把来电交给 `CallManager` 之前调用。app 在后台时事件流是停的，
    /// 而通话记录的变化（对方挂断、别处接听）要靠它送达，mock 的假信令（`mock.sip`）也走它，所以先连上。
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

    /// 后台收尾。
    /// - Parameter pending: 收尾前要等它做完的同步（通话结束后拉通话记录），最多等 `pendingSyncLimit`。
    private func suspendForBackground(after pending: Task<Void, Never>? = nil) {
        let backgroundTask = BackgroundTask(name: "simlink.suspend") {
            // 时间到了还没收尾完：直接挂起数据库，宁可让进行中的写失败也不能被系统杀。
            AppDatabase.suspendAll()
        }
        events.stop()
        let generation = foregroundGeneration
        Task {
            defer { backgroundTask.end() }
            await drafts.flush()
            if let pending {
                // 同步在系统给的后台时间里做完再停；超时就不等了，下面的 stop 会取消它，回前台时再补。
                _ = await Self.withTimeLimit(Self.pendingSyncLimit) { await pending.value }
            }
            // 每过一个 await 都核对：收尾期间回过前台的话，这次收尾已经作废，不能再停同步、注销、挂起数据库。
            // 会话已经关了（比如同步收到 401、正在清库）也一样：shutdown 自己收尾，这里再挂起数据库会让清库写不进去。
            guard generation == foregroundGeneration, !isShutDown else { return }
            await sync.stop()
            guard generation == foregroundGeneration, !isShutDown else {
                // stop 在途时回到了前台：前台那次 start 可能排在 stop 前面、被它撤掉了，补一次（已在订阅时是空操作）。
                // 只在此刻仍在前台时补；又退到后台的话，由更新的那次收尾负责停。
                if isForeground, !isShutDown { await sync.start() }
                return
            }
            let unregistered = await calls.unregisterIfIdle()
            guard generation == foregroundGeneration, !isShutDown else {
                if unregistered, isForeground, !isShutDown { try? await calls.ensureRegistered() }
                return
            }
            // 收尾期间来了电话、或者开始在后台做事（`performInBackground`）的话不能再挂起。
            if !isForeground, !isShutDown, !calls.hasLiveCall, backgroundOperations == 0 { AppDatabase.suspendAll() }
        }
    }

    /// 后台收尾最多等通话结束后那次同步多久。系统给后台任务的时间通常有半分钟，这里远小于它；万一先到期，到期回调照样挂起数据库。
    private static let pendingSyncLimit: Duration = .seconds(10)

    /// 后台时有通话变成进行中，事件流必须连着（通话记录的变化、mock 的假信令都靠它）。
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
        if let call, Self.needsCallAudio(call.phase), callPath(for: call.id) == .callChannel {
            // app 内界面模式：没有 CallKit 替我们激活会话，到了要出声的阶段自己激活（CallKit 模式下是空操作）。
            // mock 的假信令没有声音，不碰会话（和以前一样，界面测试里也不会因此弹麦克风权限）。
            audio.callDidStart()
            audio.activateForCallIfManaged()
        }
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

    /// 去电发出后、来电接听后才收发声音；来电振铃时还不需要（和 CallKit 激活会话的时机一致）。
    private static func needsCallAudio(_ phase: CallPhase) -> Bool {
        switch phase {
        case .dialing, .remoteRinging, .connecting, .active: true
        case .incomingRinging, .ended: false
        }
    }

    private func callDidEnd(_ call: CallSession) {
        guard !isShutDown else { return }
        // 通话记录以服务端为准，结束后拉一次。
        let synced = spawn { await $0.sync.syncNow() }
        if !isForeground, !isShutDown {
            Task {
                // onCallEnded 与 hasLiveCall 清零在同一轮里，等一拍再判断。
                await Task.yield()
                // 后台挂断的：先让这次同步做完（通话记录、未接角标），再停同步、挂起数据库。
                if !isForeground, !calls.hasLiveCall { suspendForBackground(after: synced) }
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
        observe({ database.observeGatewayConfig() }) { session, config in
            session.gatewayConfig = config
            session.didLoadGatewayConfig = true
        }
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
