import Foundation
import Synchronization

/// `GatewayEventSource` 的实现：维持一条到 `GET /v1/stream` 的 SSE 连接，多路分发给所有订阅者。
///
/// - 断线后指数退避重连（默认 1s 起、翻倍、上限 30s、±20% 抖动）。连接收到过注释或事件、
///   或者持续了 `stableConnection`（默认 10 秒）才算真正连上过，退避才重置。
/// - 45 秒（可配）收不到任何字节视为死连接并重连。服务端每 15 秒发一次 keepalive 注释。
/// - 服务端返回 401 时停止重连：状态变成 `.unauthorized`，并调用 `onUnauthorized`。上层应引导重新配对。
/// - 新订阅者加入时如果已连接，会立刻收到一个 `.connected`（订阅者据此触发一次同步）。
///
/// 订阅流在 `stop()` 后不会结束，再次 `start()` 会继续收到事件；订阅方取消迭代即退订。
public final class GatewayEventStream: GatewayEventSource, Sendable {
    public struct Configuration: Hashable, Sendable {
        /// 第一次重连前的等待。
        public var initialBackoff: Duration
        /// 退避上限（含抖动后）。
        public var maxBackoff: Duration
        /// 抖动比例：实际等待在 `[d·(1-jitter), d·(1+jitter)]` 里均匀取。设 0 便于测试。
        public var jitter: Double
        /// 多久收不到任何字节就认为连接已死。要明显大于服务端 keepalive 间隔（15 秒）。
        public var idleTimeout: Duration
        /// 连接持续这么久（即使没收到任何数据）也算稳定，断开后退避重置。
        public var stableConnection: Duration

        public init(
            initialBackoff: Duration = .seconds(1),
            maxBackoff: Duration = .seconds(30),
            jitter: Double = 0.2,
            idleTimeout: Duration = .seconds(45),
            stableConnection: Duration = .seconds(10)
        ) {
            self.initialBackoff = initialBackoff
            self.maxBackoff = maxBackoff
            self.jitter = jitter
            self.idleTimeout = idleTimeout
            self.stableConnection = stableConnection
        }
    }

    public enum ConnectionState: Hashable, Sendable {
        /// 没有启动，或已 `stop()`。
        case stopped
        case connecting
        case connected
        /// 断线后等待重连。`retryIn` 是这一轮的退避时长。
        case waitingToReconnect(retryIn: Duration)
        /// 服务端返回 401：已停止重连，需要重新配对。
        case unauthorized
    }

    private let hub: Hub
    private let runner: Runner

    /// 连真实网关。
    public convenience init(
        credentials: Credentials,
        session: URLSession = URLSessionEventStreamTransport.defaultSession,
        configuration: Configuration = Configuration(),
        onUnauthorized: (@Sendable () -> Void)? = nil
    ) {
        self.init(
            transport: URLSessionEventStreamTransport(credentials: credentials, session: session),
            configuration: configuration, clock: ContinuousClock(), onUnauthorized: onUnauthorized
        )
    }

    /// 注入连接和时钟（测试用 ManualClock 驱动退避和静默超时，不用真等）。
    public init<C: Clock>(
        transport: any EventStreamTransport,
        configuration: Configuration = Configuration(),
        clock: C,
        onUnauthorized: (@Sendable () -> Void)? = nil
    ) where C.Duration == Duration {
        let origin = clock.now
        hub = Hub(onUnauthorized: onUnauthorized)
        runner = Runner(
            transport: transport, configuration: configuration, hub: hub,
            now: { origin.duration(to: clock.now) },
            sleep: { try await clock.sleep(for: $0) }
        )
    }

    deinit {
        hub.stop()
    }

    // MARK: - 订阅

    public func subscribe() -> AsyncStream<GatewayEvent> {
        hub.subscribe()
    }

    /// 当前连接状态。
    public var state: ConnectionState { hub.currentState }

    /// 连接状态变化。订阅时先收到当前状态。
    public func stateUpdates() -> AsyncStream<ConnectionState> {
        hub.subscribeState()
    }

    // MARK: - 控制

    /// 开始连接。已经在跑时什么也不做；`.unauthorized` 之后可以再次 `start()`。
    public func start() {
        hub.start { [runner] generation in
            Task { await runner.run(generation: generation) }
        }
    }

    /// 断开并停止重连。已连接的订阅者会收到 `.disconnected`。
    public func stop() {
        hub.stop()
    }

    /// 立刻重连，跳过当前的退避等待（比如 app 回到前台、网络恢复时）。
    public func reconnectNow() {
        hub.stop()
        start()
    }

    // MARK: - 退避

    /// 第 `attempt` 次重连（从 0 起）前的等待。`random` 取 `[0, 1)`。
    static func backoff(attempt: Int, configuration c: Configuration, random: Double) -> Duration {
        let factor = pow(2.0, Double(min(max(attempt, 0), 30)))
        var d = c.initialBackoff * factor
        if d > c.maxBackoff { d = c.maxBackoff }
        if c.jitter > 0 {
            d = d * (1 + c.jitter * (random * 2 - 1))
        }
        return min(max(d, .zero), c.maxBackoff)
    }

    // MARK: - 事件映射

    struct SyncHintData: Decodable { var seq: Int64? }
    struct StatusData: Decodable { var modem: ModemStatus }
    struct MockSIPData: Decodable {
        var type: String
        var callID: String
        var result: CallRecord.Result?
        enum CodingKeys: String, CodingKey {
            case type, result
            case callID = "call_id"
        }
    }

    /// SSE 事件 → `GatewayEvent`。不认识的事件、解不出来的数据返回 nil（忽略）；
    /// 只有 `sync` 例外：数据坏了也当作"该同步了"。
    static func map(_ e: SSEParser.Event) -> GatewayEvent? {
        let data = Data(e.data.utf8)
        let decoder = HTTPTransport.jsonDecoder
        switch e.event {
        case "sync":
            return .syncHint(seq: (try? decoder.decode(SyncHintData.self, from: data))?.seq)
        case "status":
            guard let s = try? decoder.decode(StatusData.self, from: data) else { break }
            return .modem(s.modem)
        case "call":
            guard let c = try? decoder.decode(CallRecord.self, from: data) else { break }
            return .call(c)
        case "mock.sip":
            guard let m = try? decoder.decode(MockSIPData.self, from: data) else { break }
            switch m.type {
            case "invite": return .mockSIP(.invite(callID: m.callID))
            case "ringing": return .mockSIP(.ringing(callID: m.callID))
            case "answered": return .mockSIP(.answered(callID: m.callID))
            case "ended": return .mockSIP(.ended(callID: m.callID, result: m.result))
            default: return nil
            }
        default:
            return nil
        }
        Log.stream.error("事件 \(e.event, privacy: .public) 数据解码失败，忽略")
        return nil
    }
}

// MARK: - 订阅者与状态（加锁的共享状态）

extension GatewayEventStream {
    /// 订阅者表和连接状态。`generation` 每次 start/stop 加一，过期的 runner 发来的更新一律丢弃。
    final class Hub: Sendable {
        private struct State {
            var events: [UInt64: AsyncStream<GatewayEvent>.Continuation] = [:]
            var states: [UInt64: AsyncStream<ConnectionState>.Continuation] = [:]
            var nextID: UInt64 = 0
            var connection: ConnectionState = .stopped
            var generation: UInt64 = 0
            var task: Task<Void, Never>?
        }

        private let state = Mutex(State())
        private let onUnauthorized: (@Sendable () -> Void)?

        init(onUnauthorized: (@Sendable () -> Void)?) {
            self.onUnauthorized = onUnauthorized
        }

        var currentState: ConnectionState { state.withLock { $0.connection } }

        func subscribe() -> AsyncStream<GatewayEvent> {
            let (stream, continuation) = AsyncStream.makeStream(
                of: GatewayEvent.self, bufferingPolicy: .bufferingNewest(256)
            )
            let id = state.withLock { s in
                let id = s.nextID
                s.nextID += 1
                s.events[id] = continuation
                if s.connection == .connected { continuation.yield(.connected) }
                return id
            }
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { _ = $0.events.removeValue(forKey: id) }
            }
            return stream
        }

        func subscribeState() -> AsyncStream<ConnectionState> {
            let (stream, continuation) = AsyncStream.makeStream(
                of: ConnectionState.self, bufferingPolicy: .bufferingNewest(16)
            )
            let id = state.withLock { s in
                let id = s.nextID
                s.nextID += 1
                s.states[id] = continuation
                continuation.yield(s.connection)
                return id
            }
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { _ = $0.states.removeValue(forKey: id) }
            }
            return stream
        }

        func start(_ spawn: (UInt64) -> Task<Void, Never>) {
            state.withLock { s in
                guard s.task == nil else { return }
                s.generation += 1
                Self.transition(&s, to: .connecting)
                s.task = spawn(s.generation)
            }
        }

        func stop() {
            let task = state.withLock { s -> Task<Void, Never>? in
                s.generation += 1
                let t = s.task
                s.task = nil
                Self.transition(&s, to: .stopped)
                return t
            }
            task?.cancel()
        }

        /// runner 报告状态变化。返回 false 表示这个 runner 已过期，应当退出。
        @discardableResult
        func update(_ new: ConnectionState, generation: UInt64) -> Bool {
            state.withLock { s in
                guard s.generation == generation else { return false }
                Self.transition(&s, to: new)
                return true
            }
        }

        func broadcast(_ event: GatewayEvent, generation: UInt64) {
            state.withLock { s in
                guard s.generation == generation else { return }
                for c in s.events.values { c.yield(event) }
            }
        }

        func unauthorized(generation: UInt64) {
            let fire = state.withLock { s -> Bool in
                guard s.generation == generation else { return false }
                Self.transition(&s, to: .unauthorized)
                s.task = nil
                return true
            }
            if fire { onUnauthorized?() }
        }

        /// 在锁内改状态，并按"进入/离开 connected"给事件订阅者发 `.connected` / `.disconnected`。
        private static func transition(_ s: inout State, to new: ConnectionState) {
            let old = s.connection
            guard old != new else { return }
            s.connection = new
            if new == .connected {
                for c in s.events.values { c.yield(.connected) }
            } else if old == .connected {
                for c in s.events.values { c.yield(.disconnected) }
            }
            for c in s.states.values { c.yield(new) }
        }
    }
}

// MARK: - 连接循环

extension GatewayEventStream {
    struct IdleTimeout: Error {}

    /// 记录最后一次收到字节的时刻（相对时钟起点的时长），以及这条连接是否收到过完整的注释或事件。
    final class Activity: Sendable {
        private let last: Mutex<Duration>
        private let received = Mutex(false)
        let connectedAt: Duration
        init(_ now: Duration) {
            last = Mutex(now)
            connectedAt = now
        }
        func touch(_ now: Duration) { last.withLock { $0 = now } }
        var value: Duration { last.withLock { $0 } }
        func markReceived() { received.withLock { $0 = true } }

        /// 反代接受后立刻断开的连接不算连上过，否则退避永远停在 1 秒。
        func wasHealthy(now: Duration, stableAfter: Duration) -> Bool {
            received.withLock { $0 } || now - connectedAt >= stableAfter
        }
    }

    struct Runner: Sendable {
        let transport: any EventStreamTransport
        let configuration: Configuration
        let hub: Hub
        let now: @Sendable () -> Duration
        let sleep: @Sendable (Duration) async throws -> Void

        func run(generation: UInt64) async {
            var attempt = 0
            while !Task.isCancelled {
                guard hub.update(.connecting, generation: generation) else { return }
                var activity: Activity?
                do {
                    let chunks = try await transport.open()
                    guard hub.update(.connected, generation: generation) else { return }
                    Log.stream.info("事件流已连接")
                    let current = Activity(now())
                    activity = current
                    try await consume(chunks, activity: current, generation: generation)
                    if Task.isCancelled { return }
                    Log.stream.info("事件流被服务端关闭")
                } catch GatewayError.unauthorized {
                    Log.stream.error("事件流 401，停止重连")
                    hub.unauthorized(generation: generation)
                    return
                } catch is CancellationError {
                    return
                } catch is IdleTimeout {
                    Log.stream.error("事件流 \(configuration.idleTimeout.components.seconds) 秒无数据，判定为死连接")
                } catch {
                    Log.stream.error("事件流断开：\(String(describing: error), privacy: .public)")
                }
                if Task.isCancelled { return }
                if let activity, activity.wasHealthy(now: now(), stableAfter: configuration.stableConnection) {
                    attempt = 0
                }

                let delay = GatewayEventStream.backoff(
                    attempt: attempt, configuration: configuration, random: Double.random(in: 0..<1)
                )
                attempt += 1
                guard hub.update(.waitingToReconnect(retryIn: delay), generation: generation) else { return }
                do {
                    try await sleep(delay)
                } catch {
                    return
                }
            }
        }

        /// 读一条连接直到它结束、出错或静默超时。
        private func consume(
            _ chunks: AsyncThrowingStream<Data, any Error>, activity: Activity, generation: UInt64
        ) async throws {
            let idle = configuration.idleTimeout
            let hub = hub
            let now = now
            let sleep = sleep
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    var parser = SSEParser()
                    for try await chunk in chunks {
                        activity.touch(now())
                        let events = parser.feed(chunk)
                        if parser.sawMessage { activity.markReceived() }
                        for e in events {
                            if let event = GatewayEventStream.map(e) {
                                hub.broadcast(event, generation: generation)
                            }
                        }
                    }
                }
                group.addTask {
                    while true {
                        let deadline = activity.value + idle
                        let t = now()
                        if t >= deadline { throw IdleTimeout() }
                        try await sleep(deadline - t)
                    }
                }
                // 任一子任务结束（连接关闭/出错/超时）就收工，另一个取消掉。
                defer { group.cancelAll() }
                try await group.next()
            }
        }
    }
}
