import Foundation

/// 事件流的底层连接：建立一条到 `GET /v1/stream` 的连接，逐块交出原始字节。
/// 抽成协议是为了测试能注入假连接，验证重连和静默超时。
public protocol EventStreamTransport: Sendable {
    /// 建立连接，收到 2xx 响应头后返回。
    /// - 服务端返回 401 时必须抛 `GatewayError.unauthorized`（事件流据此停止重连）。
    /// - 其他失败随便抛，都会触发退避重连。
    /// - 返回的序列在连接正常关闭时结束，出错时抛错；序列被丢弃（迭代方取消）时应断开连接。
    func open() async throws -> AsyncThrowingStream<Data, any Error>
}

/// 基于 `URLSession.bytes(for:)` 的真实连接。
///
/// 凭据是密封模式时自动改走 `SealedEventStreamTransport`（`POST {root}/e`），交出的字节和明文 SSE 一样，
/// 调用方不用区分。
public struct URLSessionEventStreamTransport: EventStreamTransport {
    /// 事件流专用 session：请求超时放宽到 120 秒，死连接由 `GatewayEventStream` 的静默超时判定。
    public static var defaultSession: URLSession { .simlinkStream }

    let http: HTTPTransport
    let sealed: SealedEventStreamTransport?

    public init(credentials: Credentials, session: URLSession = URLSessionEventStreamTransport.defaultSession) {
        http = HTTPTransport(baseURL: credentials.baseURL, token: credentials.token, session: session, timeout: 120)
        sealed = credentials.isSealed ? SealedEventStreamTransport(credentials: credentials, session: session) : nil
    }

    public func open() async throws -> AsyncThrowingStream<Data, any Error> {
        if let sealed { return try await sealed.open() }
        var req = http.request("GET", ["v1", "stream"], accept: "text/event-stream")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await http.session.bytes(for: req)
        } catch {
            throw HTTPTransport.mapTransportError(error)
        }
        guard let resp = response as? HTTPURLResponse else {
            throw GatewayError.decoding("响应不是 HTTP")
        }
        guard (200..<300).contains(resp.statusCode) else {
            // 错误体很短，读一点用来取错误码；读不到也不影响按状态码映射。
            var body = Data()
            do {
                for try await b in bytes {
                    body.append(b)
                    if body.count >= 4096 { break }
                }
            } catch {}
            throw HTTPTransport.mapHTTPError(status: resp.statusCode, body: body)
        }

        return AsyncThrowingStream { continuation in
            let reader = Task {
                var chunk = Data()
                do {
                    for try await b in bytes {
                        chunk.append(b)
                        // 按行交出，keepalive 注释能及时刷新静默计时。
                        if b == 0x0A || chunk.count >= 4096 {
                            continuation.yield(chunk)
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty { continuation.yield(chunk) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: HTTPTransport.mapTransportError(error))
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }
}
