import Foundation

/// 密封事件流（docs/transport.md 5.2）：`POST {root}/e`，请求体是 Noise 握手消息 1；
/// 响应是若干 `长度(4) ‖ 字节` 的块，第一块是握手消息 2，之后每块是一条 SSE 事件的密文。
///
/// 交出的字节和明文 SSE 完全一样（每条事件文本后补上结束事件的空行），所以 `GatewayEventStream`、
/// `SSEParser` 不用改，心跳 `: keepalive` 照样刷新静默计时。
///
/// - "连上"指验证了 home 的握手消息 2，而不是拿到 200：`open()` 在那之后才返回。
/// - 外层非 2xx（edge 的 404/429/503……）是传输层错误，**绝不**抛 `.unauthorized`，事件流会退避重连。
/// - 块解不开、顺序不对、在块中间断开：结束这条连接（抛传输层错误），由事件流的重连逻辑接手。
public struct SealedEventStreamTransport: EventStreamTransport {
    /// 单块上限。事件都很短（填充后一般 256 或 1024 字节），这个上限只防坏长度导致巨大的分配。
    static let maxChunkLength = 4 << 20

    let url: URL
    /// nil：凭据里的密钥坏了。
    let keys: SealedKeys?
    let session: URLSession
    let timeout: TimeInterval

    public init(credentials: Credentials, session: URLSession = URLSessionEventStreamTransport.defaultSession) {
        url = credentials.url(for: .events)
        keys = try? credentials.sealedKeys()
        self.session = session
        timeout = 120
    }

    public func open() async throws -> AsyncThrowingStream<Data, any Error> {
        // 密钥坏了只能重新配对：按 401 处理，事件流据此停止重连。
        guard let keys, let handshake = try? NoiseChannelHandshake(keys: keys, channel: .events) else {
            Log.stream.error("凭据里的 Noise 密钥无效")
            throw GatewayError.unauthorized
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        req.httpBody = handshake.message1

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: req)
        } catch {
            throw HTTPTransport.mapTransportError(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw GatewayError.transport("响应不是 HTTP")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw HTTPTransport.relayError(http)
        }

        // 第一块是握手消息 2。
        var iterator = bytes.makeAsyncIterator()
        var decoder = ChunkDecoder(maxChunkLength: Self.maxChunkLength)
        var message2: Data?
        do {
            while message2 == nil, let b = try await iterator.next() {
                message2 = try decoder.append(b)
            }
        } catch {
            throw Self.mapStreamError(error)
        }
        guard let message2 else {
            throw GatewayError.transport("事件流在握手应答之前就关闭了")
        }
        let channel: NoiseChannelSession
        do {
            channel = try handshake.finish(message2: message2)
        } catch {
            Log.stream.error("事件流握手应答验证失败：\(String(describing: error), privacy: .public)")
            throw GatewayError.transport("事件流握手应答无法验证")
        }

        return AsyncThrowingStream { continuation in
            let reader = Task { [iterator, decoder] in
                var iterator = iterator
                var decoder = decoder
                do {
                    while let b = try await iterator.next() {
                        guard let chunk = try decoder.append(b) else { continue }
                        // 隐式计数器：块丢了、乱序了、被改了都会在这里解不开。
                        var event = try SealedFrame.unpad(try channel.open(chunk))
                        // 密封帧里的事件文本不含末尾空行；补上，SSEParser 才会派发。
                        event.append(contentsOf: [0x0A, 0x0A])
                        continuation.yield(event)
                    }
                    if decoder.hasPartialChunk {
                        throw GatewayError.transport("事件流在块中间断开")
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.mapStreamError(error))
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    static func mapStreamError(_ error: any Error) -> any Error {
        if error is SealError {
            Log.stream.error("事件流块无法解开：\(String(describing: error), privacy: .public)")
            return GatewayError.transport("事件流数据无法解密")
        }
        return HTTPTransport.mapTransportError(error)
    }
}
