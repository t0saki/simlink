import Foundation
import Network
import Synchronization
import Testing
@testable import SimlinkCallTransport

/// `NWCallSocket` 对着本机回环地址上的 `NWListener` WebSocket 服务端：升级请求的头、二进制消息往返、关闭码。
/// 只用 localhost，不访问外部网络。
@Suite("NWCallSocket（本机回环）")
struct NWCallSocketTests {
    @Test("升级请求带 Authorization；二进制消息原样往返；服务端的关闭码传上来")
    func roundTrip() async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }
        let port = try await server.ready()

        let queue = DispatchQueue(label: "test.socket")
        let events = EventLog()
        let socket = NWCallSocketFactory().makeSocket(
            url: URL(string: "ws://localhost:\(port)/v1/call")!,
            headers: ["Authorization": "Bearer tok-test"],
            queue: queue
        )
        queue.sync { socket.start { events.append($0) } }
        try await events.wait("ready") { $0.contains { if case .ready = $0 { true } else { false } } }
        #expect(
            server.requestHeaders.contains { $0.name.lowercased() == "authorization" && $0.value == "Bearer tok-test" },
            "升级请求的头：\(server.requestHeaders.map(\.name))"
        )

        let payload = Data((0..<200).map { UInt8($0 & 0xFF) })
        // nil：completion 还没调；true / false：调了，有没有出错。
        let sentOK = Mutex<Bool?>(nil)
        queue.sync { socket.send(payload) { error in sentOK.withLock { $0 = error == nil } } }
        try await events.wait("echo") { $0.contains { if case .message(let d) = $0 { d == payload } else { false } } }
        #expect(sentOK.withLock { $0 } == true, "send 的 completion 应当已经无错调用")

        // 服务端用 4503 关闭（edge：home 不在线）。
        server.closeAll(code: 4503)
        try await events.wait("closed") { $0.contains { if case .closed = $0 { true } else { false } } }
        let closedCode = events.snapshot.compactMap { event -> UInt16?? in
            if case .closed(let code, _) = event { return .some(code) }
            return nil
        }.first
        #expect(closedCode == .some(4503))
    }

    @Test("连不上：报 closed（交给上层退避重连），不会一直卡着")
    func connectFailure() async throws {
        // 先占一个端口再关掉，确保没人在听。
        let server = try LoopbackWebSocketServer()
        let port = try await server.ready()
        server.stop()
        try await Task.sleep(for: .milliseconds(50))

        let queue = DispatchQueue(label: "test.socket.fail")
        let events = EventLog()
        let socket = NWCallSocket(url: URL(string: "ws://localhost:\(port)/v1/call")!, headers: [:], queue: queue)
        queue.sync { socket.start { events.append($0) } }
        try await events.wait("closed") { $0.contains { if case .closed(nil, _) = $0 { true } else { false } } }
    }

    @Test("升级请求的请求行：GET 通道路径（密封模式的 /a/<secret>/c 也一样原样带上）")
    func upgradeRequestLine() async throws {
        let raw = try RawTCPServer()
        defer { raw.stop() }
        let port = try await raw.ready()
        let queue = DispatchQueue(label: "test.socket.raw")
        let socket = NWCallSocket(
            url: URL(string: "ws://localhost:\(port)/a/phone-secret/c")!, headers: [:], queue: queue
        )
        queue.sync { socket.start { _ in } }
        let request = try await raw.firstRequest()
        let lines = request.components(separatedBy: "\r\n")
        #expect(lines.first == "GET /a/phone-secret/c HTTP/1.1")
        #expect(lines.contains { $0.lowercased().hasPrefix("upgrade: websocket") })
        #expect(!lines.contains { $0.lowercased().hasPrefix("authorization:") }, "密封模式不带 token")
        queue.sync { socket.close(code: 1000) }
    }

    @Test("关闭码换算")
    func closeCodes() {
        #expect(NWCallSocket.rawCode(NWCallSocket.closeCode(1000)) == 1000)
        #expect(NWCallSocket.rawCode(NWCallSocket.closeCode(1001)) == 1001)
        #expect(NWCallSocket.rawCode(NWCallSocket.closeCode(4503)) == 4503)
        #expect(NWCallSocket.rawCode(NWCallSocket.closeCode(3001)) == 3001)
    }
}

// MARK: - 支撑

final class EventLog: Sendable {
    private let events = Mutex<[CallSocketEvent]>([])

    func append(_ event: CallSocketEvent) { events.withLock { $0.append(event) } }
    var snapshot: [CallSocketEvent] { events.withLock { $0 } }

    func wait(_ what: String, _ condition: ([CallSocketEvent]) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition(snapshot) { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("等不到：\(what)；已有事件 \(snapshot)")
        throw CancellationError()
    }
}

/// 本机回环上的最小 WebSocket 服务端：记下升级请求的头，把收到的二进制消息原样发回。
final class LoopbackWebSocketServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "test.server")
    private let listener: NWListener
    private final class State: @unchecked Sendable {
        // 只在锁里读写。
        let lock = Mutex(())
        var headers: [(name: String, value: String)] = []
        var connections: [NWConnection] = []
        var port: UInt16?

        func with<T>(_ body: (State) -> T) -> T { lock.withLock { _ in body(self) } }
    }

    private let state = State()

    init() throws {
        let parameters = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        let state = self.state
        // 要在建 listener 之前设：参数在建的时候就定下来了。
        ws.setClientRequestHandler(queue) { _, headers in
            state.with { $0.headers = headers }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        let listener = self.listener
        listener.stateUpdateHandler = { newState in
            if case .ready = newState, let port = listener.port?.rawValue {
                state.with { $0.port = port }
            }
        }
        listener.newConnectionHandler = { [queue] connection in
            state.with { $0.connections.append(connection) }
            connection.start(queue: queue)
            Self.echo(connection)
        }
        listener.start(queue: queue)
    }

    var requestHeaders: [(name: String, value: String)] { state.with { $0.headers } }

    func ready() async throws -> UInt16 {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let port = state.with({ $0.port }) { return port }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("本机 WebSocket 服务端没起来")
        throw CancellationError()
    }

    func closeAll(code: UInt16) {
        let connections = state.with { $0.connections }
        for connection in connections {
            let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
            metadata.closeCode = NWCallSocket.closeCode(code)
            let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
            connection.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
        }
    }

    func stop() {
        listener.cancel()
        state.with { $0.connections }.forEach { $0.cancel() }
    }

    private static func echo(_ connection: NWConnection) {
        connection.receiveMessage { content, context, _, error in
            guard error == nil else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if metadata?.opcode == .binary, let content {
                let reply = NWProtocolWebSocket.Metadata(opcode: .binary)
                let replyContext = NWConnection.ContentContext(identifier: "echo", metadata: [reply])
                connection.send(content: content, contentContext: replyContext, isComplete: true, completion: .contentProcessed { _ in })
            }
            echo(connection)
        }
    }
}

/// 本机回环上的裸 TCP 服务端：只读下客户端发来的第一段字节（WebSocket 升级请求）。
final class RawTCPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "test.raw")
    private let listener: NWListener
    private let received = Mutex<(port: UInt16?, bytes: Data, connections: [NWConnection])>((nil, Data(), []))

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        let listener = self.listener
        listener.stateUpdateHandler = { [weak self] newState in
            if case .ready = newState, let port = listener.port?.rawValue {
                self?.received.withLock { $0.port = port }
            }
        }
        listener.newConnectionHandler = { [weak self, queue] connection in
            guard let server = self else { return }
            server.received.withLock { $0.connections.append(connection) }
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, _ in
                guard let data else { return }
                server.received.withLock { $0.bytes.append(data) }
            }
        }
        listener.start(queue: queue)
    }

    func ready() async throws -> UInt16 {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let port = received.withLock({ $0.port }) { return port }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("本机 TCP 服务端没起来")
        throw CancellationError()
    }

    func firstRequest() async throws -> String {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let bytes = received.withLock { $0.bytes }
            if let text = String(data: bytes, encoding: .utf8), text.contains("\r\n\r\n") { return text }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("没有收到升级请求")
        throw CancellationError()
    }

    func stop() {
        listener.cancel()
        received.withLock { $0.connections }.forEach { $0.cancel() }
    }
}
