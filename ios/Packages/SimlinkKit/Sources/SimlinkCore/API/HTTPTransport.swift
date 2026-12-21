import Foundation

/// 网关 HTTP 请求的公共部分：拼 URL、带鉴权头、把各种失败统一映射成 `GatewayError`。
/// `HTTPGatewayClient`、`Pairing`、事件流共用，保证错误口径一致。
///
/// `sealed` 不为 nil 时（密封模式，docs/transport.md 4.4），`send` 不直接请求 `/v1/*`，
/// 而是把同样的请求装进信封、经 `{root}/x` 的 Noise 会话发出去；调用方看到的返回值和错误口径不变。
struct HTTPTransport: Sendable {
    let baseURL: URL
    let token: String?
    let session: URLSession
    let timeout: TimeInterval
    var sealed: SealedRequestChannel? = nil

    /// 按凭据建立：密封模式时取这份凭据共享的 `x` 会话（同一份凭据的所有客户端共用一次握手）。
    init(credentials: Credentials, session: URLSession, timeout: TimeInterval) {
        self.init(
            baseURL: credentials.baseURL, token: credentials.token, session: session, timeout: timeout,
            sealed: credentials.isSealed ? SealedRequestChannel.shared(for: credentials) : nil
        )
    }

    init(
        baseURL: URL, token: String?, session: URLSession, timeout: TimeInterval,
        sealed: SealedRequestChannel? = nil
    ) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
        self.timeout = timeout
        self.sealed = sealed
    }

    static let jsonDecoder = JSONDecoder()

    static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    // MARK: - URL

    /// 路径段和查询参数都只保留 RFC 3986 的 unreserved 字符，其余全部百分号编码。
    /// 尤其是 `+`：号码 `+8613800138000` 放在查询串里不编码会被服务端当成空格。
    static let unreserved: CharacterSet = {
        var s = CharacterSet()
        s.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return s
    }()

    static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    /// `segments` 拼在根地址已有的路径之后（根地址可以带反向代理前缀，如 `https://host/gw`）。
    func url(_ segments: [String], query: [(String, String)] = []) -> URL {
        Self.url(base: baseURL, segments, query: query)
    }

    static func url(base: URL, _ segments: [String], query: [(String, String)] = []) -> URL {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false) ?? URLComponents()
        var prefix = c.percentEncodedPath
        while prefix.hasSuffix("/") { prefix.removeLast() }
        c.percentEncodedPath = prefix + "/" + encodedPath(segments)
        c.percentEncodedQuery = encodedQuery(query)
        c.fragment = nil
        // baseURL 已在配对时校验过，这里拼出来的一定合法。
        return c.url ?? base
    }

    static func encodedPath(_ segments: [String]) -> String {
        segments.map(encode).joined(separator: "/")
    }

    static func encodedQuery(_ query: [(String, String)]) -> String? {
        query.isEmpty ? nil : query.map { encode($0.0) + "=" + encode($0.1) }.joined(separator: "&")
    }

    /// 相对根地址的路径加查询串（密封请求头部的 `p`），和明文模式下拼在根地址后面的部分逐字节相同。
    static func relativeTarget(_ segments: [String], query: [(String, String)] = []) -> String {
        "/" + encodedPath(segments) + (encodedQuery(query).map { "?" + $0 } ?? "")
    }

    func request(
        _ method: String, _ segments: [String], query: [(String, String)] = [],
        body: Data? = nil, accept: String = "application/json", timeout: TimeInterval? = nil
    ) -> URLRequest {
        var r = URLRequest(url: url(segments, query: query))
        r.httpMethod = method
        r.timeoutInterval = timeout ?? self.timeout
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.setValue(accept, forHTTPHeaderField: "Accept")
        if let token {
            r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        if let body {
            r.httpBody = body
            r.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    // MARK: - 发送

    /// 发请求并检查状态码。非 2xx 映射成 `GatewayError`；被取消时抛 `CancellationError`。
    func send(
        _ method: String, _ segments: [String], query: [(String, String)] = [], body: Data? = nil
    ) async throws -> Data {
        if let sealed {
            return try await sendSealed(sealed, method, segments, query: query, body: body)
        }
        let req = request(method, segments, query: query, body: body)
        // 日志只记方法和前两段路径：后面的 id、查询串（可能含号码）都不记。
        let logPath = "/" + segments.prefix(2).joined(separator: "/")
        let started = ContinuousClock.now
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            let mapped = Self.mapTransportError(error)
            Log.gateway.error("\(method, privacy: .public) \(logPath, privacy: .public) 失败：\(String(describing: mapped), privacy: .public)")
            throw mapped
        }
        guard let http = response as? HTTPURLResponse else {
            throw GatewayError.decoding("响应不是 HTTP")
        }
        let elapsed = ContinuousClock.now - started
        Log.gateway.debug("\(method, privacy: .public) \(logPath, privacy: .public) -> \(http.statusCode) (\(elapsed.components.seconds)s)")
        guard (200..<300).contains(http.statusCode) else {
            throw Self.mapHTTPError(status: http.statusCode, body: data)
        }
        return data
    }

    func sendJSON<Response: Decodable>(
        _ method: String, _ segments: [String], query: [(String, String)] = [], body: Data? = nil,
        as type: Response.Type = Response.self
    ) async throws -> Response {
        let data = try await send(method, segments, query: query, body: body)
        return try Self.decode(type, from: data)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try jsonDecoder.decode(type, from: data)
        } catch {
            throw GatewayError.decoding(describe(decodingError: error))
        }
    }

    static func body<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try makeEncoder().encode(value)
        } catch {
            throw GatewayError.decoding("请求体编码失败：\(error)")
        }
    }

    // MARK: - 错误映射

    struct ErrorEnvelope: Decodable {
        struct Body: Decodable {
            var code: String
            var message: String?
        }
        var error: Body
    }

    static func mapHTTPError(status: Int, body: Data) -> GatewayError {
        let envelope = try? jsonDecoder.decode(ErrorEnvelope.self, from: body)
        let code = envelope?.error.code
        switch (status, code) {
        case (401, _): return .unauthorized
        case (410, _): return .cursorExpired
        case (503, "modem_offline"): return .modemOffline
        case (409, "busy"): return .busy
        default:
            return .server(
                status: status,
                code: code ?? "http_\(status)",
                message: envelope?.error.message ?? HTTPURLResponse.localizedString(forStatusCode: status)
            )
        }
    }

    /// 传输层错误。取消单独抛 `CancellationError`，调用方不应把它当成网络故障。
    static func mapTransportError(_ error: any Error) -> any Error {
        if error is CancellationError || Task.isCancelled { return CancellationError() }
        if let g = error as? GatewayError { return g }
        if let u = error as? URLError {
            if u.code == .cancelled { return CancellationError() }
            // 不用 String(describing:)：userInfo 里带完整 URL，可能含号码。
            return GatewayError.transport("URLError \(u.code.rawValue): \(u.localizedDescription)")
        }
        return GatewayError.transport((error as NSError).localizedDescription)
    }

    static func describe(decodingError error: any Error) -> String {
        guard let e = error as? DecodingError else { return "\(error)" }
        func path(_ c: DecodingError.Context) -> String {
            c.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
        }
        switch e {
        case .keyNotFound(let key, let c): return "缺少字段 \(path(c)).\(key.stringValue)"
        case .typeMismatch(_, let c): return "类型不对 \(path(c))：\(c.debugDescription)"
        case .valueNotFound(_, let c): return "值为空 \(path(c))"
        case .dataCorrupted(let c): return "数据损坏 \(path(c))：\(c.debugDescription)"
        @unknown default: return "\(e)"
        }
    }
}

extension URLSession {
    /// 普通接口用的默认 session：单次请求 15 秒超时（按高延迟链路留余量），不缓存、不存 cookie、不等网络恢复。
    static let simlinkDefault: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = HTTPGatewayClient.defaultTimeout
        c.timeoutIntervalForResource = 60
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// 事件流用的 session：长连接，空闲判定由 `GatewayEventStream` 自己做（45 秒），
    /// 这里的超时只要比它宽松就行。
    static let simlinkStream: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 120
        c.timeoutIntervalForResource = 7 * 24 * 3600
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
}
