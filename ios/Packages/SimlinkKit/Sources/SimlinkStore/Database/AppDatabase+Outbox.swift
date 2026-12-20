import Foundation
import GRDB

// 发件箱与乐观写操作的落库部分，供 `MessageService` 使用。

extension AppDatabase {
    // MARK: - 发件箱

    /// 插入一条本地未确认的发件。
    func insertLocalMessage(peer: PeerID, body: String, clientID: String, now: Int64) async throws -> Message {
        let message = Message(
            id: Self.localMessageIDPrefix + clientID, peer: peer, direction: .outgoing, body: body,
            timestamp: now, status: .queued, isRead: true, clientID: clientID)
        try await writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO message (id, peer, direction, body, ts, status, error, is_read, client_id, is_local)
                    VALUES (?, ?, 'out', ?, ?, 'queued', NULL, 1, ?, 1)
                    """,
                arguments: [message.id, peer, body, now, clientID])
            try Self.pruneTombstones(now: now, db)
        }
        return message
    }

    /// 网关接受了发送：用服务端的消息替换本地行。
    /// 同步已经先一步带来了这条消息时以同步为准（它可能比这次响应更新），只删掉本地行。
    /// 本地行在提交期间被用户删了（有墓碑）时不插回来，改为入队删除服务端那条；`enqueuedDelete` 为 true。
    func confirmLocalMessage(
        clientID: String, with server: Message
    ) async throws -> (message: Message?, enqueuedDelete: Bool) {
        try await writer.write { db in
            if try Self.absorbTombstoned(clientID: clientID, serverID: server.id, db) {
                return (nil, true)
            }
            let syncedRID = try Int64.fetchOne(
                db, sql: "SELECT rid FROM message WHERE id = ? AND is_local = 0", arguments: [server.id])
            if syncedRID != nil {
                try db.execute(
                    sql: "DELETE FROM message WHERE client_id = ? AND is_local = 1", arguments: [clientID])
            } else {
                var confirmed = server
                if confirmed.clientID == nil { confirmed.clientID = clientID }
                try Self.upsertServerMessage(confirmed, db)
            }
            let row = try Row.fetchOne(db, sql: "SELECT * FROM message WHERE id = ?", arguments: [server.id])
            return (row.map(Message.init(row:)), false)
        }
    }

    /// 没送到网关就失败了：本地行标 failed。行已经不在（被删或已对账）时返回 nil。
    func failLocalMessage(clientID: String, reason: String) async throws -> Message? {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE message SET status = 'failed', error = ? WHERE client_id = ? AND is_local = 1",
                arguments: [reason, clientID])
            return try Self.localMessage(clientID: clientID, db)
        }
    }

    /// 重发前把本地行恢复成 queued，时间挪到现在（排到会话末尾）。
    func requeueLocalMessage(clientID: String, now: Int64) async throws -> Message? {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE message SET status = 'queued', error = NULL, ts = ? WHERE client_id = ? AND is_local = 1",
                arguments: [now, clientID])
            return try Self.localMessage(clientID: clientID, db)
        }
    }

    /// 上次没等到结果就被杀掉的发件：本地未确认且仍是 queued。
    func interruptedLocalMessages() async throws -> [Message] {
        try await writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM message WHERE is_local = 1 AND status = 'queued' ORDER BY ts, rid"
            ).map(Message.init(row:))
        }
    }

    func message(clientID: String) async throws -> Message? {
        try await writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM message WHERE client_id = ?", arguments: [clientID])
                .map(Message.init(row:))
        }
    }

    private static func localMessage(clientID: String, _ db: Database) throws -> Message? {
        try Row.fetchOne(
            db, sql: "SELECT * FROM message WHERE client_id = ? AND is_local = 1", arguments: [clientID]
        ).map(Message.init(row:))
    }

    // MARK: - 乐观写操作

    /// 本地生效并入队，同一个事务。返回是否真的入队了（没什么可做时不入队）。
    func markThreadReadLocally(peer: PeerID, now: Int64) async throws -> Bool {
        try await writer.write { db in
            let upTo = try Int64.fetchOne(
                db,
                sql: "SELECT MAX(ts) FROM message WHERE peer = ? AND direction = 'in' AND is_read = 0",
                arguments: [peer])
            guard let upTo else { return false }
            let op = PendingOperation.markThreadRead(peer: peer, upToTimestamp: upTo)
            try op.applyLocally(db)
            try Self.enqueue(op, now: now, db)
            return true
        }
    }

    /// 删一条消息。本地未确认的只删本地，但留下墓碑：它可能已被网关受理，确认或同步晚到时再删服务端那条。
    func deleteMessageLocally(id: String, now: Int64) async throws -> Bool {
        try await writer.write { db in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT is_local, client_id FROM message WHERE id = ?", arguments: [id])
            else { return false }
            let isLocal: Bool = row["is_local"]
            let op = PendingOperation.deleteMessage(id: id)
            try op.applyLocally(db)
            guard !isLocal else {
                if let clientID: String = row["client_id"] {
                    try Self.addTombstone(clientID: clientID, now: now, db)
                }
                return false
            }
            try Self.enqueue(op, now: now, db)
            return true
        }
    }

    /// 删整个会话：本地消息（含未确认的）和草稿都删掉；服务端有消息时才入队，
    /// 界限取本地见过的最后一条服务端消息的 `ts`。未确认的发件同样留墓碑。
    func deleteThreadLocally(peer: PeerID, now: Int64) async throws -> Bool {
        try await writer.write { db in
            let upTo = try Int64.fetchOne(
                db, sql: "SELECT MAX(ts) FROM message WHERE peer = ? AND is_local = 0", arguments: [peer])
            let localClientIDs = try String.fetchAll(
                db, sql: "SELECT client_id FROM message WHERE peer = ? AND is_local = 1 AND client_id IS NOT NULL",
                arguments: [peer])
            for clientID in localClientIDs {
                try Self.addTombstone(clientID: clientID, now: now, db)
            }
            try db.execute(sql: "DELETE FROM message WHERE peer = ?", arguments: [peer])
            try db.execute(sql: "DELETE FROM draft WHERE peer = ?", arguments: [peer])
            guard let upTo else { return false }
            try Self.enqueue(.deleteThread(peer: peer, upToTimestamp: upTo), now: now, db)
            return true
        }
    }

    // MARK: - 墓碑

    /// 墓碑保留时长：覆盖网关保留 client_id 映射的 7 天（docs/api.md 3.4），之后同一 client_id 不会再出现。
    static let tombstoneLifetime: Int64 = 7 * 24 * 3600 * 1000

    static func addTombstone(clientID: String, now: Int64, _ db: Database) throws {
        try db.execute(
            sql: "INSERT OR IGNORE INTO local_tombstone (client_id, deleted_at) VALUES (?, ?)",
            arguments: [clientID, now])
        try pruneTombstones(now: now, db)
    }

    static func pruneTombstones(now: Int64, _ db: Database) throws {
        try db.execute(
            sql: "DELETE FROM local_tombstone WHERE deleted_at < ?", arguments: [now - tombstoneLifetime])
    }

    /// 服务端带回了一条已被用户删掉的本地发件：返回 true 表示调用方不要落库。
    /// 第一次遇到时入队删除服务端那条；之后（状态更新、410 重放）只跳过，不重复入队。
    static func absorbTombstoned(clientID: String, serverID: String, _ db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT deleted_at, server_id FROM local_tombstone WHERE client_id = ?", arguments: [clientID])
        else { return false }
        // 本地行还在说明墓碑过时了（理论上不会），以本地为准。
        let stillLocal = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM message WHERE client_id = ?)", arguments: [clientID]) ?? false
        guard !stillLocal else { return false }
        let enqueuedFor: String? = row["server_id"]
        if enqueuedFor != serverID {
            try enqueue(.deleteMessage(id: serverID), now: row["deleted_at"], db)
            try db.execute(
                sql: "UPDATE local_tombstone SET server_id = ? WHERE client_id = ?", arguments: [serverID, clientID])
        }
        return true
    }

    func tombstoneCount() async throws -> Int {
        try await writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM local_tombstone") ?? 0 }
    }

    func markCallsSeenLocally(now: Int64) async throws -> Bool {
        try await writer.write { db in
            let upTo = try Int64.fetchOne(
                db,
                sql: "SELECT MAX(start_ts) FROM call WHERE direction = 'in' AND result = 'missed' AND is_seen = 0")
            guard let upTo else { return false }
            let op = PendingOperation.markCallsSeen(upToTimestamp: upTo)
            try op.applyLocally(db)
            try Self.enqueue(op, now: now, db)
            return true
        }
    }
}
