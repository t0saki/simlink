import Foundation
import GRDB

// 同步落库：把服务端变更流应用到本地。

extension AppDatabase {
    /// 当前同步游标；从没同步过时是 `SyncPage.initialCursor`。
    public func cursor() async throws -> String {
        try await writer.read { db in try Meta.get(MetaKey.cursor, db) ?? SyncPage.initialCursor }
    }

    /// 在一个事务里应用整页事件并把游标推进到 `page.next`。重复应用同一页结果不变。
    public func apply(_ page: SyncPage) async throws {
        _ = try await apply(page, expectedCursor: nil, resetFirst: false)
    }

    /// 同步引擎用的版本。
    /// - `expectedCursor`：库里的游标不等于它就什么也不做并返回 false（别的进程已经推进过了）。
    /// - `resetFirst`：在同一个事务里先清空同步来的数据，这样 410 重置不会让界面闪一下空。
    func apply(_ page: SyncPage, expectedCursor: String?, resetFirst: Bool) async throws -> Bool {
        try await writer.write { db in
            if let expectedCursor {
                let current = try Meta.get(MetaKey.cursor, db) ?? SyncPage.initialCursor
                guard current == expectedCursor else { return false }
            }
            if resetFirst {
                try Self.clearSyncedData(db)
            }
            for item in page.events {
                try Self.applyEvent(item.event, db)
            }
            try Self.overlayPendingOperations(db)
            try Meta.set(MetaKey.cursor, page.next, db)
            return true
        }
    }

    /// 游标失效时用：清空同步来的消息和通话记录、游标。
    /// 保留草稿、本地未确认的发件、待办操作和缓存的配置与状态。
    public func resetAll() async throws {
        try await writer.write { db in try Self.clearSyncedData(db) }
        Log.database.notice("synced data cleared")
    }

    /// 解除配对：删光所有数据。
    public func wipe() async throws {
        try await writer.write { db in
            for table in ["message", "call", "draft", "meta", "pending_op", "local_tombstone"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
        Log.database.notice("database wiped")
    }

    func needsFullResync() async throws -> Bool {
        try await writer.read { db in try Meta.get(MetaKey.needsFullResync, db) != nil }
    }

    // MARK: - 事件

    static func clearSyncedData(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM message WHERE is_local = 0")
        try db.execute(sql: "DELETE FROM call")
        try Meta.set(MetaKey.cursor, nil, db)
        try Meta.set(MetaKey.needsFullResync, nil, db)
    }

    static func applyEvent(_ event: SyncEvent, _ db: Database) throws {
        switch event {
        case .messageUpsert(let message):
            try upsertServerMessage(message, db)
        case .messageDelete(let id):
            try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [id])
        case .threadRead(let peer, let upTo):
            try db.execute(
                sql: "UPDATE message SET is_read = 1 WHERE peer = ? AND direction = 'in' AND ts <= ? AND is_read = 0",
                arguments: [peer, upTo])
        case .threadDelete(let peer, let upTo):
            // 只删服务端来的、ts ≤ upTo 的消息。之后的新消息、本地未确认的发件和草稿都不动：
            // 410 后从头回放、或自己删会话的回声都会带来旧的 thread.delete，不能误删它们。
            try db.execute(
                sql: "DELETE FROM message WHERE peer = ? AND is_local = 0 AND ts <= ?",
                arguments: [peer, upTo])
        case .callUpsert(let call):
            try upsertCall(call, db)
        case .unknown:
            break
        }
    }

    /// 服务端确认过的消息落库。带 client_id 时顺带替换本地的乐观行（原地改，保住排序位置）。
    /// 用户已经删掉的本地发件（有墓碑）不落库，改为入队删除服务端那条。
    static func upsertServerMessage(_ m: Message, _ db: Database) throws {
        if let clientID = m.clientID, try absorbTombstoned(clientID: clientID, serverID: m.id, db) {
            return
        }
        if let clientID = m.clientID,
            let otherRID = try Int64.fetchOne(
                db, sql: "SELECT rid FROM message WHERE client_id = ? AND id != ?", arguments: [clientID, m.id])
        {
            let idTaken = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM message WHERE id = ?)", arguments: [m.id]) ?? false
            if idTaken {
                try db.execute(sql: "DELETE FROM message WHERE rid = ?", arguments: [otherRID])
            } else {
                try db.execute(sql: "UPDATE message SET id = ? WHERE rid = ?", arguments: [m.id, otherRID])
            }
        }
        try db.execute(
            sql: """
                INSERT INTO message (id, peer, direction, body, ts, status, error, is_read, client_id, is_local)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                ON CONFLICT(id) DO UPDATE SET
                    peer = excluded.peer, direction = excluded.direction, body = excluded.body,
                    ts = excluded.ts, status = excluded.status, error = excluded.error,
                    is_read = excluded.is_read, client_id = excluded.client_id, is_local = 0
                """,
            arguments: [
                m.id, m.peer, m.direction.rawValue, m.body, m.timestamp, m.status.rawValue, m.error, m.isRead,
                m.clientID,
            ])
    }

    static func upsertCall(_ c: CallRecord, _ db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO call (id, peer, direction, start_ts, answer_ts, end_ts, result, is_seen)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    peer = excluded.peer, direction = excluded.direction, start_ts = excluded.start_ts,
                    answer_ts = excluded.answer_ts, end_ts = excluded.end_ts, result = excluded.result,
                    is_seen = excluded.is_seen
                """,
            arguments: [
                c.id, c.peer, c.direction.rawValue, c.startTimestamp, c.answerTimestamp, c.endTimestamp,
                c.result?.rawValue, c.isSeen,
            ])
    }

    // MARK: - 缓存的网关信息

    /// 缓存网关配置。SIP 密码不落盘（置空），Keychain 里也没有：通话层 REGISTER 前要现取一次 `/v1/config`
    /// （docs/api.md 9.6）。接 SIP 栈时再决定是否把 SIP 账号放进 Keychain。
    public func saveGatewayConfig(_ config: GatewayConfig) async throws {
        var stripped = config
        stripped.sip?.password = ""
        try await writer.write { [stripped] db in try Meta.setJSON(stripped, MetaKey.gatewayConfig, db) }
    }

    public func saveGatewayStatus(_ status: GatewayStatus) async throws {
        try await writer.write { db in try Meta.setJSON(status, MetaKey.gatewayStatus, db) }
    }

    /// 事件流推来的模块状态：只替换缓存状态里的 `modem`。还没有缓存时用 `now` 建一份。
    public func saveModemStatus(_ modem: ModemStatus, now: Date = Date()) async throws {
        try await writer.write { db in
            var status = try Meta.getJSON(GatewayStatus.self, MetaKey.gatewayStatus, db)
                ?? GatewayStatus(modem: modem, serverTimestamp: now.millisecondsSince1970, version: "")
            status.modem = modem
            try Meta.setJSON(status, MetaKey.gatewayStatus, db)
        }
    }

    public func gatewayConfig() async throws -> GatewayConfig? {
        try await writer.read { db in try Meta.getJSON(GatewayConfig.self, MetaKey.gatewayConfig, db) }
    }

    public func gatewayStatus() async throws -> GatewayStatus? {
        try await writer.read { db in try Meta.getJSON(GatewayStatus.self, MetaKey.gatewayStatus, db) }
    }
}
