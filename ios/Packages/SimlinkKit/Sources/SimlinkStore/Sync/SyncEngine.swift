import Foundation
import Synchronization

/// 增量同步引擎：把网关的变更流拉到本地库。
///
/// 事件流和推送只当作"该同步了"的提示，权威数据永远来自 `GatewayClient.sync`。
/// 出错时只记录状态、等下一次触发（事件流重连、推送、前台、下拉刷新），自己不重试。
public actor SyncEngine {
    public enum State: Hashable, Sendable {
        /// 空闲。`lastSuccess` 是上次完整同步成功的时间，从没成功过为 nil。
        case idle(lastSuccess: Date?)
        case syncing
        /// 上次同步失败，等下一次触发。
        case failed(GatewayError)
        /// token 失效。引擎已停止，app 应回到配对界面。
        case unauthorized
    }

    private let client: any GatewayClient
    private let events: any GatewayEventSource
    private let database: AppDatabase
    private let pageSize: Int
    private let now: @Sendable () -> Date
    private let stateBox: StateBox

    private var eventsTask: Task<Void, Never>?
    private var infoTask: Task<Void, Never>?
    private var running: Task<Void, Never>?
    /// 同步进行中又来了触发：跑完再跑一轮。
    private var dirty = false
    /// 每次 stop() 加一：被取消的旧一轮收尾时不能改动新一轮的状态。
    private var generation = 0
    private var lastSuccess: Date?
    /// `shutdown()` 之后为 true：不再开始任何同步。
    private var isShutDown = false

    /// - Parameters:
    ///   - pageSize: 每次 `sync` 请求的 `limit`。
    ///   - now: 时钟，测试可注入。
    public init(
        client: any GatewayClient,
        events: any GatewayEventSource,
        database: AppDatabase,
        pageSize: Int = 200,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.events = events
        self.database = database
        self.pageSize = max(1, pageSize)
        self.now = now
        self.stateBox = StateBox(.idle(lastSuccess: nil))
    }

    // MARK: - 状态

    /// 当前状态，可在任意线程同步读取。
    public nonisolated var state: State { stateBox.value }

    /// 状态变化流：先发当前值，之后每次变化发一次。
    public nonisolated func stateUpdates() -> AsyncStream<State> {
        stateBox.stream()
    }

    private func setState(_ state: State) {
        stateBox.value = state
    }

    // MARK: - 生命周期

    /// 订阅事件流：`.connected` / `.syncHint` 触发同步，`.modem` 更新缓存状态，
    /// `.connected` 时顺带刷新网关状态和配置。重复调用无副作用；未授权之后再调用会重新开始。
    public func start() {
        guard eventsTask == nil, !isShutDown else { return }
        if case .unauthorized = state { setState(.idle(lastSuccess: lastSuccess)) }
        let stream = events.subscribe()
        eventsTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                await self.handle(event)
            }
        }
    }

    /// 停止订阅，并取消进行中的同步。
    public func stop() {
        eventsTask?.cancel()
        eventsTask = nil
        infoTask?.cancel()
        infoTask = nil
        running?.cancel()
        running = nil
        dirty = false
        generation += 1
        if state == .syncing { setState(.idle(lastSuccess: lastSuccess)) }
    }

    /// 永久停止，并等进行中的同步和刷新真正收尾。返回后不会再写库（解除配对清库前调用）。
    public func shutdown() async {
        isShutDown = true
        let tasks = [eventsTask, infoTask, running].compactMap { $0 }
        stop()
        for task in tasks { await task.value }
    }

    private func handle(_ event: GatewayEvent) async {
        switch event {
        case .connected:
            requestSync()
            refreshGatewayInfo()
        case .syncHint:
            requestSync()
        case .modem(let modem):
            do {
                try await database.saveModemStatus(modem, now: now())
            } catch {
                Log.sync.error("save modem status failed: \(String(describing: error), privacy: .public)")
            }
        case .disconnected, .call, .mockSIP:
            break
        }
    }

    private func refreshGatewayInfo() {
        guard !isShutDown else { return }
        infoTask?.cancel()
        infoTask = Task { [client, database] in
            // 两个请求互不影响：一个失败不耽误另一个落库。
            await self.refresh { try await database.saveGatewayStatus(try await client.status()) }
            await self.refresh { try await database.saveGatewayConfig(try await client.config()) }
        }
    }

    private func refresh(_ body: @Sendable () async throws -> Void) async {
        do {
            try await body()
        } catch GatewayError.unauthorized {
            enterUnauthorized()
        } catch {
            Log.sync.info("refresh gateway info failed: \(Self.label(error), privacy: .public)")
        }
    }

    // MARK: - 同步

    /// 立刻同步一次，返回时本地已追平（或失败）。
    /// 已经在同步时不会并发再跑，而是在当前这轮结束后补跑一轮，并等到补跑结束。
    public func syncNow() async {
        await requestSync().value
    }

    /// 测试用：当前这轮结束后是否还会补跑。
    var isDirty: Bool { dirty }

    @discardableResult
    private func requestSync() -> Task<Void, Never> {
        if isShutDown { return Task {} }
        if let running {
            dirty = true
            return running
        }
        let generation = self.generation
        let task = Task { await self.runLoop(generation) }
        running = task
        return task
    }

    private func runLoop(_ generation: Int) async {
        while generation == self.generation, state != .unauthorized, !Task.isCancelled {
            dirty = false
            await runOnce(generation)
            guard dirty else { break }
        }
        if generation == self.generation { running = nil }
    }

    private func runOnce(_ generation: Int) async {
        setState(.syncing)
        let outcome: State
        do {
            try await pullAll()
            lastSuccess = now()
            outcome = .idle(lastSuccess: lastSuccess)
        } catch GatewayError.unauthorized {
            enterUnauthorized()
            return
        } catch {
            if Task.isCancelled || error is CancellationError {
                outcome = .idle(lastSuccess: lastSuccess)
            } else if let error = error as? GatewayError {
                Log.sync.error("sync failed: \(error.logLabel, privacy: .public)")
                outcome = .failed(error)
            } else {
                Log.sync.error("sync failed locally: \(String(describing: error), privacy: .public)")
                outcome = .failed(.server(status: 0, code: "local_storage", message: localized("本地数据库出错")))
            }
        }
        // 已被 stop() 作废的一轮不再改状态。
        if generation == self.generation, state != .unauthorized { setState(outcome) }
    }

    private func pullAll() async throws {
        // 先把离线时攒下的写操作送出去，同步拉回来的才是包含它们的最新状态。
        switch await PendingOperationRunner(client: client, database: database).flush() {
        case .unauthorized: throw GatewayError.unauthorized
        case .interrupted: try Task.checkCancellation()
        case .drained, .stalled: break
        }

        var reset = try await database.needsFullResync()
        var cursor = reset ? SyncPage.initialCursor : try await database.cursor()
        var restartedAfterExpiry = false

        while true {
            try Task.checkCancellation()
            let page: SyncPage
            do {
                page = try await client.sync(since: cursor, limit: pageSize)
            } catch GatewayError.cursorExpired where !restartedAfterExpiry {
                // 服务端重置过：从头来，第一页和清库放在同一个事务里。
                Log.sync.notice("cursor expired, resyncing from scratch")
                restartedAfterExpiry = true
                reset = true
                cursor = SyncPage.initialCursor
                continue
            }

            let applied = try await database.apply(page, expectedCursor: reset ? nil : cursor, resetFirst: reset)
            guard applied else {
                // 别的进程抢先推进了游标：从它的位置接着拉。
                cursor = try await database.cursor()
                continue
            }
            reset = false
            Log.sync.debug("applied \(page.events.count, privacy: .public) events")
            // next 没前进时即使 has_more 也停下，防止服务端异常时死循环。
            guard page.hasMore, page.next != cursor else { break }
            cursor = page.next
        }
    }

    private func enterUnauthorized() {
        Log.sync.notice("gateway rejected token, sync stopped")
        setState(.unauthorized)
        stop()
    }

    private static func label(_ error: any Error) -> String {
        (error as? GatewayError)?.logLabel ?? String(describing: type(of: error))
    }
}

// MARK: - 状态容器

/// 可同步读取、可多路订阅的状态。
private final class StateBox: Sendable {
    private struct Storage {
        var value: SyncEngine.State
        var subscribers: [UUID: AsyncStream<SyncEngine.State>.Continuation] = [:]
    }

    private let storage: Mutex<Storage>

    init(_ initial: SyncEngine.State) {
        storage = Mutex(Storage(value: initial))
    }

    var value: SyncEngine.State {
        get { storage.withLock { $0.value } }
        set {
            // 在锁内 yield，保证每个订阅者看到的顺序和赋值顺序一致。
            storage.withLock { s in
                guard s.value != newValue else { return }
                s.value = newValue
                for continuation in s.subscribers.values { continuation.yield(newValue) }
            }
        }
    }

    func stream() -> AsyncStream<SyncEngine.State> {
        let (stream, continuation) = AsyncStream<SyncEngine.State>.makeStream(bufferingPolicy: .bufferingNewest(16))
        let id = UUID()
        storage.withLock { s in
            s.subscribers[id] = continuation
            continuation.yield(s.value)
        }
        continuation.onTermination = { [weak self] _ in
            _ = self?.storage.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }
}
