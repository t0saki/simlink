import Foundation
import GRDB

// 表行 ↔ Core 模型。不让 Core 的类型去遵循 GRDB 协议，免得 Core 依赖 GRDB。

extension Message {
    init(row: Row) {
        self.init(
            id: row["id"],
            peer: row["peer"],
            direction: Direction(rawValue: row["direction"]) ?? .incoming,
            body: row["body"],
            timestamp: row["ts"],
            status: Status(rawValue: row["status"]) ?? .sent,
            error: row["error"],
            isRead: row["is_read"],
            clientID: row["client_id"]
        )
    }

    /// 还没被服务端确认的本地消息（发送中、或没送到网关就失败了）。
    public var isUnconfirmed: Bool {
        id.hasPrefix(AppDatabase.localMessageIDPrefix)
    }
}

extension CallRecord {
    init(row: Row) {
        self.init(
            id: row["id"],
            peer: row["peer"],
            direction: Direction(rawValue: row["direction"]) ?? .incoming,
            startTimestamp: row["start_ts"],
            answerTimestamp: row["answer_ts"],
            endTimestamp: row["end_ts"],
            result: (row["result"] as String?).map { Result(rawValue: $0) ?? .failed },
            isSeen: row["is_seen"]
        )
    }
}

enum MetaKey {
    static let cursor = "sync.cursor"
    /// 有待办操作被服务端拒绝而丢弃，本地可能和服务端不一致：下次同步从头来。
    static let needsFullResync = "sync.needs_full_resync"
    static let gatewayConfig = "cache.gateway_config"
    static let gatewayStatus = "cache.gateway_status"
}

enum Meta {
    static func get(_ key: String, _ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key])
    }

    static func set(_ key: String, _ value: String?, _ db: Database) throws {
        if let value {
            try db.execute(
                sql: "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                arguments: [key, value])
        } else {
            try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [key])
        }
    }

    static func getJSON<T: Decodable>(_ type: T.Type, _ key: String, _ db: Database) throws -> T? {
        guard let text = try get(key, db) else { return nil }
        do {
            return try JSONDecoder().decode(T.self, from: Data(text.utf8))
        } catch {
            // 缓存坏了（比如模型改过字段）就当没有，下次刷新会覆盖。
            Log.database.error("cached \(key, privacy: .public) undecodable, ignoring")
            return nil
        }
    }

    static func setJSON<T: Encodable>(_ value: T, _ key: String, _ db: Database) throws {
        let data = try JSONEncoder().encode(value)
        try set(key, String(decoding: data, as: UTF8.self), db)
    }
}
