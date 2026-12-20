import Foundation
import GRDB

/// 待办队列里的一条服务端写操作。本地效果在入队时已经生效；
/// 送达之前每应用一页同步都会再叠加一次，免得同步把乐观更新冲掉。
enum PendingOperation: Codable, Hashable, Sendable {
    case markThreadRead(peer: PeerID, upToTimestamp: Int64)
    case deleteMessage(id: String)
    /// `upToTimestamp`：入队时本地见过的最后一条服务端消息的 `ts`。本地叠加和服务端都只删到这里，
    /// 离线删除晚到时不会连带删掉之后新收发的消息。
    case deleteThread(peer: PeerID, upToTimestamp: Int64)
    case markCallsSeen(upToTimestamp: Int64)

    var kind: String {
        switch self {
        case .markThreadRead: "thread.read"
        case .deleteMessage: "message.delete"
        case .deleteThread: "thread.delete"
        case .markCallsSeen: "calls.seen"
        }
    }

    /// 在本地库上执行这个操作的效果。必须幂等。
    func applyLocally(_ db: Database) throws {
        switch self {
        case .markThreadRead(let peer, let upTo):
            try db.execute(
                sql: """
                    UPDATE message SET is_read = 1
                    WHERE peer = ? AND direction = 'in' AND ts <= ? AND is_read = 0
                    """,
                arguments: [peer, upTo])
        case .deleteMessage(let id):
            try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [id])
        case .deleteThread(let peer, let upTo):
            try db.execute(
                sql: "DELETE FROM message WHERE peer = ? AND is_local = 0 AND ts <= ?",
                arguments: [peer, upTo])
        case .markCallsSeen(let upTo):
            try db.execute(
                sql: """
                    UPDATE call SET is_seen = 1
                    WHERE direction = 'in' AND result = 'missed' AND start_ts <= ? AND is_seen = 0
                    """,
                arguments: [upTo])
        }
    }

    func send(with client: any GatewayClient) async throws {
        switch self {
        case .markThreadRead(let peer, let upTo):
            try await client.markThreadRead(peer: peer, upToTimestamp: upTo)
        case .deleteMessage(let id):
            try await client.deleteMessage(id: id)
        case .deleteThread(let peer, let upTo):
            try await client.deleteThread(peer: peer, upToTimestamp: upTo)
        case .markCallsSeen(let upTo):
            try await client.markCallsSeen(upToTimestamp: upTo)
        }
    }
}

struct StoredOperation: Sendable {
    var id: Int64
    var operation: PendingOperation
    /// 已经因 5xx / 429 失败的次数（传输层、模块离线这类失败不计）。
    var attempts: Int = 0
}

extension AppDatabase {
    static func enqueue(_ op: PendingOperation, now: Int64, _ db: Database) throws {
        let payload = String(decoding: try JSONEncoder().encode(op), as: UTF8.self)
        try db.execute(
            sql: "INSERT INTO pending_op (kind, payload, created_at) VALUES (?, ?, ?)",
            arguments: [op.kind, payload, now])
    }

    static func pendingOperations(_ db: Database) throws -> [StoredOperation] {
        try Row.fetchAll(db, sql: "SELECT id, payload, attempts FROM pending_op ORDER BY id").compactMap { row in
            let payload: String = row["payload"]
            guard let op = try? JSONDecoder().decode(PendingOperation.self, from: Data(payload.utf8)) else {
                // 解不开的操作（理论上只有降级后才会出现）：留着也送不出去，直接丢弃。
                try db.execute(sql: "DELETE FROM pending_op WHERE id = ?", arguments: [row["id"]])
                return nil
            }
            return StoredOperation(id: row["id"], operation: op, attempts: row["attempts"])
        }
    }

    /// 把还没送达的操作重新叠加到本地数据上。
    static func overlayPendingOperations(_ db: Database) throws {
        for stored in try pendingOperations(db) {
            try stored.operation.applyLocally(db)
        }
    }

    func firstPendingOperation() async throws -> StoredOperation? {
        try await writer.write { db in try Self.pendingOperations(db).first }
    }

    func pendingOperationCount() async throws -> Int {
        try await writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_op") ?? 0 }
    }

    func completeOperation(id: Int64, dropped: Bool) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM pending_op WHERE id = ?", arguments: [id])
            if dropped {
                try Meta.set(MetaKey.needsFullResync, "1", db)
            }
        }
    }

    /// 记一次失败。`counts` 为 false 的（传输层、模块离线、忙）只记原因，不占重试次数。
    func recordOperationFailure(id: Int64, reason: String, counts: Bool) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE pending_op SET attempts = attempts + ?, last_error = ? WHERE id = ?",
                arguments: [counts ? 1 : 0, reason, id])
        }
    }
}
