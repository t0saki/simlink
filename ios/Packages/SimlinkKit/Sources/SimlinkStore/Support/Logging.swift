import os

/// Store 模块的日志。约束：不记短信正文、完整号码、token；号码用 `redacted`（只留后 4 位）。
enum Log {
    static let subsystem = "SimlinkKit"
    static let database = Logger(subsystem: subsystem, category: "store.database")
    static let sync = Logger(subsystem: subsystem, category: "store.sync")
    static let outbox = Logger(subsystem: subsystem, category: "store.outbox")
}

extension String {
    /// 日志里用的号码，口径与 Core 的 `LogRedaction` 一致。
    var redacted: String { LogRedaction.number(self) }
}
