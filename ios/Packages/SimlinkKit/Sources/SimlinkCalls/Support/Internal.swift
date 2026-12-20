import Foundation
import os
import Synchronization

// 日志约束同 SimlinkCore：不记号码全文（用 `LogRedaction.number`），不记 token、密码。

enum CallsLog {
    static let manager = Logger(subsystem: "SimlinkKit", category: "calls")
    static let simulated = Logger(subsystem: "SimlinkKit", category: "calls.simulated")
    static let push = Logger(subsystem: "SimlinkKit", category: "calls.push")
}

/// 长期订阅任务的持有者：自身释放时取消全部任务，
/// 这样 `@MainActor` 类不需要隔离的 deinit。
final class TaskBag: Sendable {
    private let tasks = Mutex<[Task<Void, Never>]>([])

    func add(_ task: Task<Void, Never>) {
        tasks.withLock { $0.append(task) }
    }

    func cancelAll() {
        let all = tasks.withLock { tasks in
            defer { tasks.removeAll() }
            return tasks
        }
        all.forEach { $0.cancel() }
    }

    deinit { cancelAll() }
}

/// 日志里只留 callID 前 8 位，够对日志又不刷屏。
func shortID(_ callID: String) -> String {
    String(callID.prefix(8))
}

/// 把底层错误转成可读描述。只用错误类别，不带服务端原文（可能含号码）。
func readableDescription(of error: any Error) -> String {
    if let gatewayError = error as? GatewayError {
        switch gatewayError {
        case .unauthorized: return "网关拒绝访问，需要重新配对"
        case .modemOffline: return "模块不在线"
        case .busy: return "模块正忙"
        case .transport: return "网络连接失败"
        case .server(let status, _, _): return "网关返回错误（\(status)）"
        case .decoding, .cursorExpired: return "网关响应异常"
        }
    }
    if error is CancellationError { return "操作已取消" }
    return "未知错误"
}
