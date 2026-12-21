import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import SimlinkCallTransport
@testable import SimlinkCore
import SimlinkMedia

// MARK: - 手动拨的计时器

/// 手动推进的 `CallScheduler`：到期的定时器在 `advance` 里按截止时间先后、在各自的队列上同步执行。
final class ManualScheduler: CallScheduler {
    private struct Item {
        let id: Int
        let deadline: UInt64
        let queue: DispatchQueue
        let work: @Sendable () -> Void
    }

    private struct State {
        var now: UInt64 = 1_000_000_000
        var items: [Item] = []
        var nextID = 0
    }

    private let state = Mutex(State())

    func now() -> UInt64 { state.withLock { $0.now } }

    var pendingCount: Int { state.withLock { $0.items.count } }

    func schedule(after delay: Duration, on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) -> any CallTimerToken {
        let id = state.withLock { s in
            defer { s.nextID += 1 }
            let deadline = s.now + UInt64(max(0, delay.nanosecondsClamped))
            s.items.append(Item(id: s.nextID, deadline: deadline, queue: queue, work: work))
            return s.nextID
        }
        return Token(scheduler: self, id: id)
    }

    /// 推进时间，到期的定时器依次执行（执行中新排的、也到期了的，同样执行）。
    func advance(by duration: Duration) {
        let target = state.withLock { $0.now } + UInt64(duration.nanosecondsClamped)
        while true {
            let next: Item? = state.withLock { s in
                guard let index = s.items.indices.filter({ s.items[$0].deadline <= target })
                    .min(by: { (s.items[$0].deadline, s.items[$0].id) < (s.items[$1].deadline, s.items[$1].id) })
                else { return nil }
                let item = s.items.remove(at: index)
                s.now = max(s.now, item.deadline)
                return item
            }
            guard let next else { break }
            next.queue.sync { next.work() }
        }
        state.withLock { $0.now = max($0.now, target) }
    }

    fileprivate func cancel(_ id: Int) {
        state.withLock { $0.items.removeAll { $0.id == id } }
    }

    private struct Token: CallTimerToken {
        let scheduler: ManualScheduler
        let id: Int
        func cancel() { scheduler.cancel(id) }
    }
}

// MARK: - 假 socket

/// 脚本化的 WebSocket：记下发出的每条消息，测试决定什么时候握手成功、送来什么、什么时候断。
final class FakeSocket: CallSocket {
    let url: URL
    let headers: [String: String]
    let queue: DispatchQueue

    private struct State {
        var handler: (@Sendable (CallSocketEvent) -> Void)?
        var sent: [Data] = []
        var closeCode: UInt16?
    }

    private let state = Mutex(State())

    init(url: URL, headers: [String: String], queue: DispatchQueue) {
        self.url = url
        self.headers = headers
        self.queue = queue
    }

    var sent: [Data] { state.withLock { $0.sent } }
    var closeCode: UInt16? { state.withLock { $0.closeCode } }
    var isClosed: Bool { closeCode != nil }

    func start(_ handler: @escaping @Sendable (CallSocketEvent) -> Void) {
        state.withLock { $0.handler = handler }
    }

    func send(_ message: Data, completion: (@Sendable ((any Error)?) -> Void)?) {
        let closed = state.withLock { s in
            if s.closeCode == nil { s.sent.append(message) }
            return s.closeCode != nil
        }
        completion?(closed ? CallSocketClosed() : nil)
    }

    func close(code: UInt16) {
        state.withLock { s in
            if s.closeCode == nil { s.closeCode = code }
            s.handler = nil
        }
    }

    // 测试一侧：事件都在 socket 的队列上送达，和 NWConnection 一样。

    func emit(_ event: CallSocketEvent) {
        let handler = state.withLock { $0.handler }
        queue.async { handler?(event) }
        queue.sync {}
    }

    func open() { emit(.ready) }
    func deliver(_ data: Data) { emit(.message(data)) }
    func drop(code: UInt16? = nil) { emit(.closed(code: code, reason: "test")) }
}

final class FakeSocketFactory: CallSocketFactory {
    private let made = Mutex<[FakeSocket]>([])

    var sockets: [FakeSocket] { made.withLock { $0 } }

    func makeSocket(url: URL, headers: [String: String], queue: DispatchQueue) -> any CallSocket {
        let socket = FakeSocket(url: url, headers: headers, queue: queue)
        made.withLock { $0.append(socket) }
        return socket
    }
}

// MARK: - 假 home

/// 在一条假 socket 的另一头扮演 home：密封模式下用 SimlinkCore 的 Noise 应答方握手、加解密。
@MainActor
final class FakeHomePeer {
    let socket: FakeSocket
    private let homeKey: Curve25519.KeyAgreement.PrivateKey?
    private var c2h: NoiseCipherState?
    private var h2c: NoiseCipherState?
    /// 已经解过的 socket.sent 条数（握手消息 1 也算一条）。
    private var cursor = 0
    private(set) var received: [CallChannelMessage] = []

    init(socket: FakeSocket, homeKey: Curve25519.KeyAgreement.PrivateKey?) {
        self.socket = socket
        self.homeKey = homeKey
    }

    var isSealed: Bool { homeKey != nil }

    /// WebSocket 握手成功；密封模式下再完成 Noise 握手。返回时 app 已经发出了 attach / dial。
    func accept(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        socket.open()
        if let homeKey {
            await waitUntil("握手消息 1", sourceLocation: sourceLocation) { self.socket.sent.count >= 1 }
            var responder = try NoiseHandshake(
                role: .responder, prologue: Noise.prologue(channel: "c"), staticKey: homeKey
            )
            let payload = try responder.readMessage(socket.sent[0])
            #expect(payload.isEmpty, "握手消息 1 的载荷必须为空", sourceLocation: sourceLocation)
            let message2 = try responder.writeMessage()
            let (c2h, h2c) = try responder.split()
            self.c2h = c2h
            self.h2c = h2c
            cursor = 1
            socket.deliver(message2)
        }
        await waitUntil("hello", sourceLocation: sourceLocation) { self.pull(); return !self.received.isEmpty }
    }

    /// 密封模式下让握手停在一半：WebSocket 通了、收到 app 的握手消息 1，消息 2 先不回。用 `finishHandshake()` 放行。
    func openHoldingHandshake(sourceLocation: SourceLocation = #_sourceLocation) async {
        socket.open()
        await waitUntil("握手消息 1", sourceLocation: sourceLocation) { self.socket.sent.count >= 1 }
    }

    /// 回握手消息 2（接 `openHoldingHandshake()`）。连接已经被 app 关掉的话，这条消息 app 收不到。
    func finishHandshake() throws {
        guard let homeKey else { return }
        var responder = try NoiseHandshake(role: .responder, prologue: Noise.prologue(channel: "c"), staticKey: homeKey)
        _ = try responder.readMessage(socket.sent[0])
        let message2 = try responder.writeMessage()
        (c2h, h2c) = try responder.split()
        cursor = 1
        socket.deliver(message2)
    }

    /// 把 app 新发来的消息解出来。
    @discardableResult
    func pull() -> [CallChannelMessage] {
        let sent = socket.sent
        var fresh: [CallChannelMessage] = []
        while cursor < sent.count {
            let raw = sent[cursor]
            cursor += 1
            let plain: Data
            if c2h != nil {
                guard let opened = try? c2h!.decrypt(ciphertext: raw) else {
                    Issue.record("home 解不开 app 的消息")
                    continue
                }
                plain = opened
            } else {
                plain = raw
            }
            guard let message = try? CallChannelMessage(decoding: plain) else {
                Issue.record("app 发来的消息格式不对")
                continue
            }
            fresh.append(message)
        }
        received += fresh
        return fresh
    }

    /// 收到的控制消息（JSON 对象）。
    var controls: [[String: Any]] {
        pull()
        return received.compactMap {
            guard case .control(let json) = $0 else { return nil }
            return try? JSONSerialization.jsonObject(with: json) as? [String: Any]
        }
    }

    var controlTypes: [String] { controls.compactMap { $0["t"] as? String } }

    /// 收到的音频帧（seq，载荷）。
    var audio: [(seq: UInt32, payload: Data)] {
        pull()
        return received.compactMap {
            guard case .audio(let seq, let payload) = $0 else { return nil }
            return (seq, payload)
        }
    }

    /// 发一条控制消息（JSON 文本）。
    func send(_ json: String) {
        deliver(.control(Data(json.utf8)))
    }

    func state(_ state: String, callID: String, result: String? = nil) {
        var object: [String: Any] = ["t": "state", "call_id": callID, "state": state, "codec": "pcmu", "ptime": 20]
        if let result { object["result"] = result }
        let json = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        deliver(.control(json))
    }

    func error(_ code: String) {
        send(#"{"t":"error","code":"\#(code)"}"#)
    }

    func sendAudio(seq: UInt32, payload: Data = Data(repeating: 0x55, count: 160)) {
        deliver(.audio(seq: seq, payload: payload))
    }

    func deliver(_ message: CallChannelMessage) {
        let plain = try! message.encoded()
        if h2c != nil {
            socket.deliver(try! h2c!.encrypt(plaintext: plain))
        } else {
            socket.deliver(plain)
        }
    }

    /// 送一条篡改过的密文。
    func deliverGarbage() {
        socket.deliver(Data(repeating: 0xAB, count: 40))
    }

    func waitFor(control type: String, count: Int = 1, sourceLocation: SourceLocation = #_sourceLocation) async {
        await waitUntil("收到 \(count) 条 \(type)", sourceLocation: sourceLocation) {
            self.controlTypes.filter { $0 == type }.count >= count
        }
    }
}

// MARK: - HTTP 兜底

/// 只用到挂断、拒接（transport 的 HTTP 兜底）和 `callReady`（`CallManager` 的来电流程，恒为 ringing）。
final class FakeFallbackClient: GatewayClient {
    private let state = Mutex<(rejected: [String], hungUp: [String], ready: [String])>(([], [], []))

    var rejectedIDs: [String] { state.withLock { $0.rejected } }
    var hungUpIDs: [String] { state.withLock { $0.hungUp } }
    var readyIDs: [String] { state.withLock { $0.ready } }

    func rejectCall(id: String) async throws { state.withLock { $0.rejected.append(id) } }
    func hangUpCall(id: String) async throws { state.withLock { $0.hungUp.append(id) } }

    /// `status()` 的结果（transport 在明文通道升级失败时用它核实凭据）。
    private let statusProbe = Mutex<(error: GatewayError, calls: Int)>((.transport("unused"), 0))
    var statusCalls: Int { statusProbe.withLock { $0.calls } }
    func setStatusError(_ error: GatewayError) { statusProbe.withLock { $0.error = error } }

    func config() async throws -> GatewayConfig { throw GatewayError.transport("unused") }
    func status() async throws -> GatewayStatus {
        throw statusProbe.withLock { s in
            s.calls += 1
            return s.error
        }
    }
    func sync(since: String, limit: Int) async throws -> SyncPage { throw GatewayError.transport("unused") }
    func sendMessage(to peer: PeerID, body: String, clientID: String) async throws -> Message {
        throw GatewayError.transport("unused")
    }
    func deleteMessage(id: String) async throws {}
    func markThreadRead(peer: PeerID, upToTimestamp: Int64) async throws {}
    func deleteThread(peer: PeerID, upToTimestamp: Int64) async throws {}
    func markCallsSeen(upToTimestamp: Int64) async throws {}
    func call(id: String) async throws -> CallRecord { throw GatewayError.transport("unused") }
    func callReady(id: String) async throws -> CallReadyResponse {
        state.withLock { $0.ready.append(id) }
        return .ringing
    }
    func updateDevice(_ info: DeviceInfo) async throws {}
    func unpair() async throws {}
}

// MARK: - 录音

final class CollectingSink: RecordingSink {
    private let count = Mutex(0)
    var samples: Int { count.withLock { $0 } }
    func append(_ samples: UnsafeBufferPointer<Int16>) { count.withLock { $0 += samples.count } }
}

// MARK: - 等待

/// 真实时间里轮询等条件成立（最多 3 秒）。通道的工作在别的队列上，所以不能只靠 Task.yield。
@MainActor
func waitUntil(
    _ description: String = "",
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @MainActor () -> Bool
) async {
    let deadline = ContinuousClock.now + .seconds(3)
    while ContinuousClock.now < deadline {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
    if condition() { return }
    Issue.record("等待的条件没有成立：\(description)", sourceLocation: sourceLocation)
}

// MARK: - 有时限的等待

/// 在后台跑一个异步调用，`value()` 最多等 3 秒（真实时间）：被测代码出错时用例失败而不是挂住整个测试进程。
@MainActor
final class Pending<T> {
    private(set) var result: Result<T, any Error>?

    init(_ body: @escaping @MainActor () async throws -> T) {
        Task { @MainActor in
            do {
                self.result = .success(try await body())
            } catch {
                self.result = .failure(error)
            }
        }
    }

    var isDone: Bool { result != nil }

    func value(sourceLocation: SourceLocation = #_sourceLocation) async throws -> T {
        await waitUntil("调用返回", sourceLocation: sourceLocation) { self.result != nil }
        guard let result else { throw PendingTimedOut() }
        return try result.get()
    }
}

struct PendingTimedOut: Error {}
