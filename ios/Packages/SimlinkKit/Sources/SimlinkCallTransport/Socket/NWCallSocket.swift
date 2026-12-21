import Foundation
import Network
import Security

/// Network.framework 上的通话 WebSocket。
///
/// 为什么不用 `URLSessionWebSocketTask`：要拿到路径的 viability / better-path 通知来尽早换线（transport.md 6.4），
/// 还要自己定 TLS 和 TCP 参数：
/// - TLS 的 ALPN 只带 `http/1.1`。`NWProtocolTLS` 默认不带 ALPN，和浏览器、URLSession 的 ClientHello 不一样；
///   中转前面的反代按 ALPN 选协议，WebSocket 升级只能走 HTTP/1.1。
/// - TCP `noDelay`：每 20 ms 一个小包，不能被 Nagle 攒着。
/// - 端点用 URL（主机名），不自己解析成 IP，NAT64 网络下由系统合成地址。
///
/// 注意：Network.framework 不走系统的 HTTP 代理设置（URLSession 走）。代理软件非 TUN 模式时，
/// 通话通道和其他接口可能走不同的出口；需要时给中转的主机名配直连规则。
///
/// `@unchecked Sendable` 的依据：可变状态（`handler`、`finished`）只在 `queue` 上读写，
/// `NWConnection` 的回调也都在这条队列上（`start(queue:)`），`CallLink` 只在这条队列上调用它。
final class NWCallSocket: CallSocket, @unchecked Sendable {
    /// 单条消息的上限。控制消息很短、音频 165 字节；放宽到 1 MiB 只是防御。
    static let maximumMessageSize = 1 << 20

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var handler: (@Sendable (CallSocketEvent) -> Void)?
    private var finished = false

    init(url: URL, headers: [String: String], queue: DispatchQueue) {
        self.queue = queue

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true

        let parameters: NWParameters
        if url.scheme?.lowercased() == "wss" {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
            parameters = NWParameters(tls: tls, tcp: tcp)
        } else {
            parameters = NWParameters(tls: nil, tcp: tcp)
        }

        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = Self.maximumMessageSize
        if !headers.isEmpty {
            ws.setAdditionalHeaders(headers.sorted { $0.key < $1.key }.map { (name: $0.key, value: $0.value) })
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)

        connection = NWConnection(to: .url(url), using: parameters)
    }

    func start(_ handler: @escaping @Sendable (CallSocketEvent) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        self.handler = handler
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.emit(.ready)
                self.receiveNext()
            case .waiting(let error):
                // 没有可用路径、或连不上：不在这里干等，交给上层退避重连（上层有宽限期）。
                self.finish(code: nil, reason: "waiting: \(error.debugDescription)")
            case .failed(let error):
                self.finish(code: nil, reason: "failed: \(error.debugDescription)")
            case .cancelled:
                self.finish(code: nil, reason: "cancelled")
            default:
                break
            }
        }
        connection.viabilityUpdateHandler = { [weak self] viable in
            self?.emit(.viabilityChanged(viable))
        }
        connection.betterPathUpdateHandler = { [weak self] better in
            if better { self?.emit(.betterPathAvailable) }
        }
        connection.start(queue: queue)
    }

    func send(_ message: Data, completion: (@Sendable ((any Error)?) -> Void)?) {
        guard !finished else {
            completion?(CallSocketClosed())
            return
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "binary", metadata: [metadata])
        connection.send(
            content: message, contentContext: context, isComplete: true,
            completion: .contentProcessed { error in completion?(error) }
        )
    }

    func close(code: UInt16) {
        guard !finished else { return }
        finished = true
        handler = nil
        let connection = self.connection
        guard connection.state == .ready else {
            connection.cancel()
            return
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = Self.closeCode(code)
        let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
        // 关闭帧交给网络栈之后再断开，home 才能看到正常的关闭码。
        connection.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - 私有

    private func receiveNext() {
        connection.receiveMessage { [weak self] content, context, isComplete, error in
            guard let self, !self.finished else { return }
            if let error {
                self.finish(code: nil, reason: "receive: \(error.debugDescription)")
                return
            }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            switch metadata?.opcode {
            case .binary?:
                self.emit(.message(content ?? Data()))
            case .close?:
                self.finish(code: metadata.flatMap { Self.rawCode($0.closeCode) }, reason: "closed by peer")
                return
            case nil where isComplete && (content?.isEmpty ?? true):
                // 连接的读端已经结束。
                self.finish(code: nil, reason: "eof")
                return
            default:
                // 文本消息协议里没有；ping / pong 由 autoReplyPing 处理。忽略。
                break
            }
            self.receiveNext()
        }
    }

    private func emit(_ event: CallSocketEvent) {
        guard !finished else { return }
        handler?(event)
    }

    private func finish(code: UInt16?, reason: String) {
        guard !finished else { return }
        let handler = self.handler
        finished = true
        self.handler = nil
        connection.cancel()
        handler?(.closed(code: code, reason: reason))
    }

    static func closeCode(_ code: UInt16) -> NWProtocolWebSocket.CloseCode {
        switch code {
        case 4000...4999: .privateCode(code)
        case 3000...3999: .applicationCode(code)
        default: NWProtocolWebSocket.CloseCode.Defined(rawValue: code).map { .protocolCode($0) } ?? .protocolCode(.normalClosure)
        }
    }

    static func rawCode(_ code: NWProtocolWebSocket.CloseCode) -> UInt16? {
        switch code {
        case .protocolCode(let defined): defined.rawValue
        case .applicationCode(let value): value
        case .privateCode(let value): value
        @unknown default: nil
        }
    }
}

/// 在已经关闭的 socket 上发送。
struct CallSocketClosed: Error {}
