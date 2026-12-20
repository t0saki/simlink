import Foundation

/// 冲刷待办操作队列的结果。
public enum PendingFlushResult: Hashable, Sendable {
    /// 队列已清空。
    case drained
    /// 遇到可重试的错误，剩下的操作留到下次（保持顺序，不跳过）。
    case stalled(GatewayError)
    /// token 失效。队列原样保留。
    case unauthorized
    /// 本地数据库出错，或任务被取消。
    case interrupted
}

/// 按入队顺序把待办操作送到网关。同一个 `AppDatabase` 上的冲刷互斥。
///
/// 错误分类（docs/api.md 1.4）：
/// - 传输层、模块离线、忙、408：留在队首稍后重试，不限次数。
/// - 5xx、429：稍后重试，但连续失败满 `maxServerFailures` 次就丢弃并全量重同步，免得一条坏操作永远堵住队列。
/// - 404：目标已经不在，视为已达成。
/// - 其他 4xx（`bad_request` 等）：服务端明确拒绝，丢弃，只记日志，不全量重同步。
/// - 401：整体停下。
struct PendingOperationRunner: Sendable {
    let client: any GatewayClient
    let database: AppDatabase

    static let maxServerFailures = 8

    func flush() async -> PendingFlushResult {
        await database.operationGate.withLock { [client, database] in
            await Self.drain(client: client, database: database)
        }
    }

    private static func drain(client: any GatewayClient, database: AppDatabase) async -> PendingFlushResult {
        while true {
            if Task.isCancelled { return .interrupted }
            let stored: StoredOperation
            do {
                guard let next = try await database.firstPendingOperation() else { return .drained }
                stored = next
            } catch {
                Log.outbox.error("read pending operation failed: \(String(describing: error), privacy: .public)")
                return .interrupted
            }

            let kind = stored.operation.kind
            do {
                try await stored.operation.send(with: client)
                try await database.completeOperation(id: stored.id, dropped: false)
                Log.outbox.debug("operation \(kind, privacy: .public) delivered")
            } catch let error as GatewayError {
                switch Disposition(error, attempts: stored.attempts) {
                case .halt:
                    return .unauthorized
                case .retryLater(let counts):
                    Log.outbox.info("operation \(kind, privacy: .public) deferred: \(error.logLabel, privacy: .public)")
                    try? await database.recordOperationFailure(id: stored.id, reason: error.logLabel, counts: counts)
                    return .stalled(error)
                case .alreadyDone:
                    // 404：目标已经不在了，本地效果与服务端一致。
                    try? await database.completeOperation(id: stored.id, dropped: false)
                case .reject:
                    // 请求本身不被接受（参数之类），重试也没用；整库重拉代价太大，只记日志。
                    Log.outbox.error("operation \(kind, privacy: .public) rejected: \(error.logLabel, privacy: .public)")
                    do {
                        try await database.completeOperation(id: stored.id, dropped: false)
                    } catch {
                        return .interrupted
                    }
                case .drop:
                    // 放弃这条（5xx 屡试不成等）：本地已生效的乐观更新与服务端不一致了，下次同步从头来一遍。
                    Log.outbox.error("operation \(kind, privacy: .public) dropped: \(error.logLabel, privacy: .public)")
                    do {
                        try await database.completeOperation(id: stored.id, dropped: true)
                    } catch {
                        return .interrupted
                    }
                }
            } catch {
                // 取消或本地库错误：操作留在队列里。
                return .interrupted
            }
        }
    }

    enum Disposition: Equatable {
        /// `counts`：这次失败是否计入 `attempts`。
        case halt, retryLater(counts: Bool), alreadyDone, reject, drop

        /// `attempts`：这条操作此前已计数的失败次数。
        init(_ error: GatewayError, attempts: Int) {
            switch error {
            case .unauthorized:
                self = .halt
            case .transport, .modemOffline, .busy:
                self = .retryLater(counts: false)
            case .server(408, _, _):
                self = .retryLater(counts: false)
            case .server(let status, _, _) where status >= 500 || status == 429:
                self = attempts + 1 >= PendingOperationRunner.maxServerFailures ? .drop : .retryLater(counts: true)
            case .server(404, _, _):
                self = .alreadyDone
            case .server(let status, _, _) where (400..<500).contains(status):
                self = .reject
            case .server, .cursorExpired, .decoding:
                self = .drop
            }
        }
    }
}

extension GatewayError {
    /// 只含错误类别和状态码的日志标签，不带服务端消息原文（可能夹带号码）。
    var logLabel: String {
        switch self {
        case .unauthorized: "unauthorized"
        case .cursorExpired: "cursor_expired"
        case .modemOffline: "modem_offline"
        case .busy: "busy"
        case .server(let status, let code, _): "server(\(status), \(code))"
        case .transport: "transport"
        case .decoding: "decoding"
        }
    }
}
