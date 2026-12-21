import Foundation
import Synchronization
import Testing
@testable import SimlinkStore

// MARK: - 数据构造

let mom: PeerID = "+8613800138000"
let friend: PeerID = "+8613912345678"
let bank: PeerID = "95588"

func incoming(_ id: String, peer: PeerID = mom, ts: Int64, read: Bool = false, body: String = "来信") -> Message {
    Message(id: id, peer: peer, direction: .incoming, body: body, timestamp: ts, status: .received, isRead: read)
}

func outgoing(
    _ id: String, peer: PeerID = mom, ts: Int64, status: Message.Status = .sent, body: String = "去信",
    clientID: String? = nil
) -> Message {
    Message(
        id: id, peer: peer, direction: .outgoing, body: body, timestamp: ts, status: status, isRead: true,
        clientID: clientID)
}

func missedCall(_ id: String, peer: PeerID = mom, start: Int64, seen: Bool = false) -> CallRecord {
    CallRecord(
        id: id, peer: peer, direction: .incoming, startTimestamp: start, endTimestamp: start + 25_000,
        result: .missed, isSeen: seen)
}

/// 把一串事件编成一页，序号从 `firstSeq` 起。
func page(_ events: [SyncEvent], firstSeq: Int64 = 1, hasMore: Bool = false) -> SyncPage {
    let sequenced = events.enumerated().map { SequencedEvent(seq: firstSeq + Int64($0.offset), event: $0.element) }
    let next = sequenced.last?.seq ?? (firstSeq - 1)
    return SyncPage(events: sequenced, next: String(next), hasMore: hasMore)
}

let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

/// 每读一次前进 1 毫秒的时钟，保证本地时间戳严格递增且可预测。
final class TickingClock: Sendable {
    private let ms: Mutex<Int64>

    init(start: Int64 = 1_800_000_000_000) {
        ms = Mutex(start)
    }

    func now() -> Date {
        let value = ms.withLock { v -> Int64 in
            v += 1
            return v
        }
        return Date(millisecondsSince1970: value)
    }
}

final class Counter: Sendable {
    private let value = Mutex(0)

    func next(_ prefix: String) -> String {
        let n = value.withLock { v -> Int in
            v += 1
            return v
        }
        return "\(prefix)\(n)"
    }
}

struct TestFailure: Error, CustomStringConvertible {
    var description: String
}

// MARK: - 等待

/// 一次性闸门：测试用来卡住假网关的某个调用，再决定何时放行。
actor Latch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

/// 从流里取值，直到满足条件为止。不依赖真实时间；整个测试有 timeLimit 兜底。
func firstValue<S: AsyncSequence>(
    in sequence: S, where predicate: (S.Element) -> Bool
) async throws -> S.Element {
    for try await value in sequence where predicate(value) {
        return value
    }
    throw TestFailure(description: "stream finished before a matching value arrived")
}

/// 让出执行权直到条件成立（只用于等待 actor 内部状态，不 sleep）。
func spin(until condition: () async -> Bool) async {
    while await !condition() {
        await Task.yield()
    }
}

// MARK: - 假网关

/// 行为接近 mock 网关的内存实现：维护一条变更流，发送按 clientID 幂等，并记录所有调用。
actor FakeGateway: GatewayClient {
    struct SendCall: Hashable, Sendable {
        var peer: PeerID
        var body: String
        var clientID: String
    }

    private(set) var events: [SequencedEvent] = []
    /// 所有调用按顺序记一笔，用于断言先后关系。
    private(set) var log: [String] = []
    private(set) var syncCalls: [String] = []
    private(set) var sendCalls: [SendCall] = []
    private(set) var operationCalls: [String] = []

    /// 依次弹出：nil 表示正常返回。
    var syncErrors: [GatewayError?] = []
    /// 依次弹出：nil 表示正常受理。
    var sendErrors: [GatewayError?] = []
    /// 依次弹出：nil 表示成功。用于标已读、删除等写操作。
    var operationErrors: [GatewayError?] = []
    /// 设置后，下一次 sync / send 会卡在闸门上（只生效一次）。
    var syncGate: Latch?
    var sendGate: Latch?
    var statusResult: Result<GatewayStatus, GatewayError> = .success(
        GatewayStatus(modem: ModemStatus(online: true, operatorName: "EXAMPLE", signalBars: 4), serverTimestamp: 1, version: "t"))
    var configResult: Result<GatewayConfig, GatewayError> = .success(sampleConfig(maxChars: 1000))

    /// 设置后游标形如 mock 的 `"<epoch>:<seq>"`，重置服务端时 epoch 换新；nil 时游标就是 seq。
    private(set) var epoch: String?
    private var epochCount = 0
    private var sentByClientID: [String: Message] = [:]
    private var serverTS: Int64 = 1_900_000_000_000
    private let syncEnteredContinuation: AsyncStream<String>.Continuation
    /// 每次进入 sync 时发出 `since`。
    nonisolated let syncEntered: AsyncStream<String>
    private let sendEnteredContinuation: AsyncStream<String>.Continuation
    nonisolated let sendEntered: AsyncStream<String>

    init() {
        (syncEntered, syncEnteredContinuation) = AsyncStream.makeStream()
        (sendEntered, sendEnteredContinuation) = AsyncStream.makeStream()
    }

    // 配置

    func emit(_ event: SyncEvent) {
        events.append(SequencedEvent(seq: Int64(events.count + 1), event: event))
    }

    /// 模拟服务端重启：变更流从头开始。
    func resetServer(with newEvents: [SyncEvent]) {
        if epoch != nil { useEpochCursors() }
        events = []
        for event in newEvents { emit(event) }
    }

    func useEpochCursors() {
        epochCount += 1
        epoch = "e\(epochCount)"
    }

    func setSyncErrors(_ errors: [GatewayError?]) { syncErrors = errors }
    func setSendErrors(_ errors: [GatewayError?]) { sendErrors = errors }
    func setOperationErrors(_ errors: [GatewayError?]) { operationErrors = errors }
    func setSyncGate(_ latch: Latch?) { syncGate = latch }
    func setSendGate(_ latch: Latch?) { sendGate = latch }
    func setStatus(_ result: Result<GatewayStatus, GatewayError>) { statusResult = result }

    // GatewayClient

    func config() async throws -> GatewayConfig {
        log.append("config")
        return try configResult.get()
    }

    func status() async throws -> GatewayStatus {
        log.append("status")
        return try statusResult.get()
    }

    func sync(since: String, limit: Int) async throws -> SyncPage {
        log.append("sync:\(since)")
        syncCalls.append(since)
        syncEnteredContinuation.yield(since)
        if let gate = syncGate {
            syncGate = nil
            await gate.wait()
        }
        if !syncErrors.isEmpty, let error = syncErrors.removeFirst() { throw error }
        guard let start = parseCursor(since), start <= events.count else { throw GatewayError.cursorExpired }
        let batch = Array(events.filter { $0.seq > start }.prefix(limit))
        let next = batch.last?.seq ?? start
        return SyncPage(events: batch, next: formatCursor(next), hasMore: next < events.count)
    }

    private func formatCursor(_ seq: Int64) -> String {
        epoch.map { "\($0):\(seq)" } ?? String(seq)
    }

    /// 与 mock 一致：`"0"` 从头；epoch 不符或格式不对返回 nil（→ 410）。
    private func parseCursor(_ s: String) -> Int64? {
        if s == SyncPage.initialCursor { return 0 }
        guard let epoch else { return Int64(s) }
        guard s.hasPrefix(epoch + ":") else { return nil }
        return Int64(s.dropFirst(epoch.count + 1))
    }

    func sendMessage(to peer: PeerID, body: String, clientID: String) async throws -> Message {
        log.append("send")
        sendCalls.append(SendCall(peer: peer, body: body, clientID: clientID))
        sendEnteredContinuation.yield(clientID)
        if let gate = sendGate {
            sendGate = nil
            await gate.wait()
        }
        if !sendErrors.isEmpty, let error = sendErrors.removeFirst() { throw error }
        if let existing = sentByClientID[clientID] { return existing }
        serverTS += 1000
        let message = Message(
            id: "m_\(sentByClientID.count + 1)", peer: peer, direction: .outgoing, body: body,
            timestamp: serverTS, status: .queued, isRead: true, clientID: clientID)
        sentByClientID[clientID] = message
        emit(.messageUpsert(message))
        return message
    }

    func deleteMessage(id: String) async throws {
        try recordOperation("delete:\(id)")
    }

    func markThreadRead(peer: PeerID, upToTimestamp: Int64) async throws {
        try recordOperation("read:\(peer):\(upToTimestamp)")
    }

    func deleteThread(peer: PeerID, upToTimestamp: Int64) async throws {
        try recordOperation("deleteThread:\(peer):\(upToTimestamp)")
    }

    func markCallsSeen(upToTimestamp: Int64) async throws {
        try recordOperation("seen:\(upToTimestamp)")
    }

    private func recordOperation(_ name: String) throws {
        log.append(name)
        operationCalls.append(name)
        if !operationErrors.isEmpty, let error = operationErrors.removeFirst() { throw error }
    }

    func call(id: String) async throws -> CallRecord { throw GatewayError.transport("unsupported") }
    func callReady(id: String) async throws -> CallReadyResponse { throw GatewayError.transport("unsupported") }
    func rejectCall(id: String) async throws { throw GatewayError.transport("unsupported") }
    func hangUpCall(id: String) async throws { throw GatewayError.transport("unsupported") }
    func updateDevice(_ info: DeviceInfo) async throws {}
    func unpair() async throws {}
}

func sampleConfig(maxChars: Int) -> GatewayConfig {
    GatewayConfig(
        sim: .init(number: "+8613700001111", operatorName: "示例移动"),
        sip: .init(
            host: "sip.example.com", port: 5061, transport: "tls", domain: "sip.example.com",
            username: "ios", password: "secret", srtp: "sdes", codecs: ["opus"], registerExpires: 120),
        limits: .init(smsMaxChars: maxChars),
        features: .init(stream: true, deliveryReport: false))
}

// MARK: - 假事件源

final class FakeEventSource: GatewayEventSource {
    private let stream: AsyncStream<GatewayEvent>
    private let continuation: AsyncStream<GatewayEvent>.Continuation
    /// 订阅被取消（引擎停止）时发一次。
    let terminated: AsyncStream<Void>

    init() {
        (stream, continuation) = AsyncStream.makeStream()
        let (terminated, terminatedContinuation) = AsyncStream<Void>.makeStream()
        self.terminated = terminated
        continuation.onTermination = { _ in
            terminatedContinuation.yield()
            terminatedContinuation.finish()
        }
    }

    func subscribe() -> AsyncStream<GatewayEvent> { stream }

    func send(_ event: GatewayEvent) {
        continuation.yield(event)
    }
}
