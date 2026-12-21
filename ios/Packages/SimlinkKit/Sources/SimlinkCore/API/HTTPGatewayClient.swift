import Foundation

/// `GatewayClient` 的 HTTPS 实现，同时实现 mock 的假 SIP 通道 `MockSIPSignaling`。
///
/// - 不做自动重试：高延迟或丢包的链路上何时重试、重试几次由调用方（同步引擎、发件箱）决定，
///   配合 `GatewayError.isRetryable` 使用。
/// - 所有失败都抛 `GatewayError`；只有调用方取消任务时抛 `CancellationError`。
public struct HTTPGatewayClient: GatewayClient, MockSIPSignaling {
    /// 普通接口的默认超时。高延迟或丢包的链路上可能抖到数秒，15 秒是"肯定出问题了"的门槛。
    public static let defaultTimeout: TimeInterval = 15

    /// 默认 session：15 秒请求超时、ephemeral（不缓存、不存 cookie）、离线时立即失败。
    public static var defaultSession: URLSession { .simlinkDefault }

    public let credentials: Credentials
    let http: HTTPTransport

    public init(credentials: Credentials, session: URLSession = HTTPGatewayClient.defaultSession) {
        self.credentials = credentials
        // 密封模式（凭据里有 Noise 密钥）时，所有请求透明地走 `{root}/x` 的共享会话。
        self.http = HTTPTransport(credentials: credentials, session: session, timeout: Self.defaultTimeout)
    }

    // MARK: - 配置与状态

    public func config() async throws -> GatewayConfig {
        try await http.sendJSON("GET", ["v1", "config"])
    }

    public func status() async throws -> GatewayStatus {
        try await http.sendJSON("GET", ["v1", "status"])
    }

    // MARK: - 同步

    public func sync(since: String, limit: Int) async throws -> SyncPage {
        let wire: WireSyncPage = try await http.sendJSON(
            "GET", ["v1", "sync"], query: [("since", since), ("limit", String(limit))]
        )
        return wire.page
    }

    // MARK: - 短信

    public func sendMessage(to peer: PeerID, body: String, clientID: String) async throws -> Message {
        let payload = try HTTPTransport.body(WireSendMessage(to: peer, body: body, clientID: clientID))
        return try await http.sendJSON("POST", ["v1", "messages"], body: payload)
    }

    public func deleteMessage(id: String) async throws {
        _ = try await http.send("DELETE", ["v1", "messages", id])
    }

    public func markThreadRead(peer: PeerID, upToTimestamp: Int64) async throws {
        let payload = try HTTPTransport.body(WireThreadRead(peer: peer, upToTs: upToTimestamp))
        _ = try await http.send("POST", ["v1", "threads", "read"], body: payload)
    }

    public func deleteThread(peer: PeerID, upToTimestamp: Int64) async throws {
        _ = try await http.send(
            "DELETE", ["v1", "threads"], query: [("peer", peer), ("up_to_ts", String(upToTimestamp))]
        )
    }

    // MARK: - 通话

    public func markCallsSeen(upToTimestamp: Int64) async throws {
        let payload = try HTTPTransport.body(WireUpTo(upToTs: upToTimestamp))
        _ = try await http.send("POST", ["v1", "calls", "seen"], body: payload)
    }

    public func call(id: String) async throws -> CallRecord {
        try await http.sendJSON("GET", ["v1", "calls", id])
    }

    public func callReady(id: String) async throws -> CallReadyResponse {
        let wire: WireCallReady = try await http.sendJSON("POST", ["v1", "calls", id, "ready"])
        return try wire.response
    }

    public func rejectCall(id: String) async throws {
        _ = try await http.send("POST", ["v1", "calls", id, "reject"])
    }

    public func hangUpCall(id: String) async throws {
        _ = try await http.send("POST", ["v1", "calls", id, "hangup"])
    }

    // MARK: - 设备

    public func updateDevice(_ info: DeviceInfo) async throws {
        let payload = try HTTPTransport.body(info)
        _ = try await http.send("PUT", ["v1", "device"], body: payload)
    }

    public func unpair() async throws {
        _ = try await http.send("DELETE", ["v1", "device"])
    }

    // MARK: - 仅 mock：假 SIP 通道

    public func mockDial(to number: String, callID: String) async throws -> CallRecord {
        let payload = try HTTPTransport.body(WireDial(to: number, callID: callID))
        return try await http.sendJSON("POST", ["mock", "sip", "dial"], body: payload)
    }

    public func mockAnswer(callID: String) async throws {
        _ = try await http.send("POST", ["mock", "sip", "calls", callID, "answer"])
    }

    public func mockHangup(callID: String) async throws {
        _ = try await http.send("POST", ["mock", "sip", "calls", callID, "hangup"])
    }

    public func mockSendDTMF(callID: String, digits: String) async throws {
        let payload = try HTTPTransport.body(WireDTMF(digits: digits))
        _ = try await http.send("POST", ["mock", "sip", "calls", callID, "dtmf"], body: payload)
    }
}
