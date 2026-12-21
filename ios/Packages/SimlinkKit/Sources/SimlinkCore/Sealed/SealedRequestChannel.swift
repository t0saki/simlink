import Foundation
import Synchronization

/// `x` 通道的会话缓存（docs/transport.md 4.4）：同一份凭据只保留一条会话，所有请求共用。
///
/// - 会话只在内存里：进程重启就重新握手，计数器不落盘，所以恢复备份、重装都不会复用 nonce。
/// - 并发请求共享同一次握手：第一个请求发起握手，其余的等它的结果，不会一拥而上各握各的。
/// - 每个请求从会话里领一个显式 nonce `n`（从 0 递增，不重复），响应用同一个 `n` 解密，因此一一绑定。
/// - home 回 `0x00`（会话未知）时由调用方 `invalidate` 再重新领；本地也会在 ttl 到期前主动换新会话。
actor SealedRequestChannel {
    struct Session: Sendable {
        /// 本地编号，用来判断"要作废的是不是当前这条"。
        let id: UInt64
        let sid: Data
        let c2h: NoiseCipherState
        let h2c: NoiseCipherState
        let expiresAt: ContinuousClock.Instant
    }

    typealias Handshake = @Sendable (SealedKeys) async throws -> (sid: Data, ttl: Int, c2h: NoiseCipherState, h2c: NoiseCipherState)

    /// nil：凭据里的密钥坏了（只有一把或长度不对），所有请求按 401 处理，引导重新配对。
    nonisolated let keys: SealedKeys?
    private var current: Session?
    private var nextNonce: UInt64 = 0
    private var pending: Task<Session, any Error>?
    private var lastID: UInt64 = 0

    init(keys: SealedKeys?) {
        self.keys = keys
    }

    // MARK: - 按凭据共享

    private struct RegistryKey: Hashable {
        var baseURL: URL
        var homePublicKey: Data?
        var devicePrivateKey: Data?
    }

    private static let registry = Mutex<[RegistryKey: SealedRequestChannel]>([:])

    /// 这份凭据共用的会话缓存。凭据里的 token、pushKey 不影响会话，不参与区分。
    static func shared(for credentials: Credentials) -> SealedRequestChannel {
        let key = RegistryKey(
            baseURL: credentials.baseURL,
            homePublicKey: credentials.homePublicKey,
            devicePrivateKey: credentials.devicePrivateKey
        )
        return registry.withLock { map in
            if let existing = map[key] { return existing }
            let keys: SealedKeys?
            do {
                keys = try credentials.sealedKeys()
            } catch {
                Log.gateway.error("凭据里的 Noise 密钥无效，需要重新配对")
                keys = nil
            }
            let channel = SealedRequestChannel(keys: keys)
            map[key] = channel
            return channel
        }
    }

    // MARK: - 会话

    /// 拿当前会话和一个新的 nonce；没有可用会话时握手（并发调用共享同一次握手）。
    func acquire(handshake: @escaping Handshake) async throws -> (Session, UInt64) {
        guard let keys else { throw GatewayError.unauthorized }
        while true {
            try Task.checkCancellation()
            // 2^64-1 是保留值；真用到这么多就换会话（实际不会发生）。
            if let s = current, ContinuousClock.now < s.expiresAt, nextNonce < .max {
                let n = nextNonce
                nextNonce += 1
                return (s, n)
            }
            current = nil
            let task: Task<Session, any Error>
            if let pending {
                task = pending
            } else {
                lastID += 1
                let id = lastID
                // 不跟随发起者取消：别的请求可能也在等这次握手。单次请求有 URLSession 超时兜底。
                task = Task {
                    let r = try await handshake(keys)
                    // 提前一点换新，免得请求在路上时会话恰好到期。
                    let margin = Duration.seconds(min(60, r.ttl / 10))
                    let expires = ContinuousClock.now + .seconds(r.ttl) - margin
                    return Session(id: id, sid: r.sid, c2h: r.c2h, h2c: r.h2c, expiresAt: expires)
                }
                pending = task
            }
            do {
                let s = try await task.value
                // 等待期间 actor 可能被重入：只有第一个醒来的等待者负责装上这条会话。
                if pending == task {
                    pending = nil
                    current = s
                    nextNonce = 0
                }
                // 刚握手拿到的会话直接用，不再看是否快到期：ttl 很短时也不会陷入反复握手。
                if current?.id == s.id, nextNonce < .max {
                    let n = nextNonce
                    nextNonce += 1
                    return (s, n)
                }
            } catch {
                if pending == task { pending = nil }
                throw error
            }
        }
    }

    /// home 说不认识这条会话：如果它还是当前会话就丢掉，下次 `acquire` 重新握手。
    func invalidate(_ session: Session) {
        if current?.id == session.id {
            current = nil
        }
    }
}

// MARK: - 经 `x` 通道发请求

extension HTTPTransport {
    /// 密封模式的 `send`：同一个请求装进信封，经 `{root}/x` 发出，解开响应后按明文模式的口径处理。
    ///
    /// 错误口径（transport.md 第 2 节）：
    /// - 外层（edge）的任何非 200（404/413/429/503/504……）、响应解不开：`GatewayError.transport`，可重试，
    ///   **绝不**当成 401。
    /// - 会话未知（`0x00`）：丢掉会话、重新握手、原请求重发一次；再失败按传输层错误。
    /// - 内层状态码：和明文模式完全一样走 `mapHTTPError`（只有这里的 401 才是 `.unauthorized`）。
    func sendSealed(
        _ channel: SealedRequestChannel, _ method: String, _ segments: [String],
        query: [(String, String)], body: Data?
    ) async throws -> Data {
        let logPath = "/" + segments.prefix(2).joined(separator: "/")
        var headers = ["accept": "application/json"]
        if let token { headers["authorization"] = "Bearer " + token }
        if body != nil { headers["content-type"] = "application/json; charset=utf-8" }
        let header = SealedEnvelope.RequestHeader(
            method: method, path: Self.relativeTarget(segments, query: query), headers: headers
        )
        let envelope: Data
        do {
            envelope = try SealedEnvelope.encodeRequest(header, body: body ?? Data())
        } catch {
            throw GatewayError.decoding("请求信封编码失败：\(error)")
        }

        let started = ContinuousClock.now
        for attempt in 1...2 {
            let (s, n) = try await channel.acquire { keys in try await self.sealedHandshake(keys) }
            let requestBody: Data
            do {
                requestBody = try XChannel.sealRequest(c2h: s.c2h, sid: s.sid, n: n, content: envelope)
            } catch {
                throw GatewayError.decoding("请求加密失败：\(error)")
            }
            let data = try await postRelay(.requests, body: requestBody, logPath: logPath)

            let content: Data
            do {
                content = try XChannel.openResponse(h2c: s.h2c, sid: s.sid, n: n, body: data)
            } catch .sessionUnknown {
                await channel.invalidate(s)
                if attempt == 1 {
                    Log.gateway.info("\(method, privacy: .public) \(logPath, privacy: .public)：会话未知，重新握手后重发")
                    continue
                }
                throw GatewayError.transport("重新握手后网关仍不认识会话")
            } catch {
                // 可能是 edge 篡改或截断；会话本身不受影响，留着。
                Log.gateway.error("\(method, privacy: .public) \(logPath, privacy: .public) 响应无法解密")
                throw GatewayError.transport("网关响应无法解密")
            }

            let responseHeader: SealedEnvelope.ResponseHeader
            let inner: Data
            do {
                (responseHeader, inner) = try SealedEnvelope.decodeResponse(content)
            } catch {
                // 已经过认证，坏了只能是 home 的问题。
                throw GatewayError.decoding("响应信封无效：\(error)")
            }
            let elapsed = ContinuousClock.now - started
            Log.gateway.debug("\(method, privacy: .public) \(logPath, privacy: .public) -> \(responseHeader.status) sealed (\(elapsed.components.seconds)s)")
            guard (200..<300).contains(responseHeader.status) else {
                throw Self.mapHTTPError(status: responseHeader.status, body: inner)
            }
            return inner
        }
        // 循环里每条路径都 return 或 throw。
        throw GatewayError.transport("重新握手后网关仍不认识会话")
    }

    /// 在 `x` 通道握手：`0x01 ‖ msg1` → `msg2`（载荷是 `{"sid","ttl"}`）。
    func sealedHandshake(_ keys: SealedKeys) async throws
        -> (sid: Data, ttl: Int, c2h: NoiseCipherState, h2c: NoiseCipherState)
    {
        let hs: NoiseChannelHandshake
        do {
            hs = try NoiseChannelHandshake(keys: keys, channel: .requests)
        } catch {
            throw GatewayError.unauthorized // 密钥在建立共享缓存时已校验过，走到这里说明凭据坏了
        }
        let data = try await postRelay(
            .requests, body: XChannel.handshakeBody(message1: hs.message1), logPath: "/x handshake"
        )
        do {
            let r = try hs.finishRaw(message2: data)
            let info = try XChannel.SessionInfo(json: r.payload)
            Log.gateway.info("x 通道握手完成，ttl \(info.ttl)s")
            return (info.sid, info.ttl, r.c2h, r.h2c)
        } catch {
            Log.gateway.error("x 通道握手应答验证失败：\(String(describing: error), privacy: .public)")
            throw GatewayError.transport("网关握手应答无法验证")
        }
    }

    /// POST 到 edge 的一个入口。外层状态码不是 200 一律是传输层错误。
    func postRelay(_ channel: SealedChannel, body: Data, logPath: String) async throws -> Data {
        var r = URLRequest(url: Self.url(base: baseURL, [channel.rawValue]))
        r.httpMethod = "POST"
        r.timeoutInterval = timeout
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        r.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        r.httpBody = body
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: r)
        } catch {
            let mapped = Self.mapTransportError(error)
            Log.gateway.error("\(logPath, privacy: .public) 失败：\(String(describing: mapped), privacy: .public)")
            throw mapped
        }
        guard let http = response as? HTTPURLResponse else {
            throw GatewayError.transport("响应不是 HTTP")
        }
        guard http.statusCode == 200 else {
            let error = Self.relayError(http)
            Log.gateway.error("\(logPath, privacy: .public) 中转返回 \(http.statusCode)")
            throw error
        }
        return data
    }

    /// edge 自己产生的错误（404/413/429/503/504）。edge 绝不产生 401，就算出现也只当传输层错误。
    static func relayError(_ response: HTTPURLResponse) -> GatewayError {
        let offline = response.value(forHTTPHeaderField: "X-Relay")?.lowercased() == "offline"
        return .transport(offline ? "网关不在线（中转 \(response.statusCode)）" : "中转返回 HTTP \(response.statusCode)")
    }
}
