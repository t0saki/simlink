import Foundation
import GRDB

// 界面用的观察与查询。观察流先发一次当前值，之后每次相关数据变了再发（相同的值不重复发）。
// 流在被取消或迭代方离开时自动停止观察。只看得到本进程的写入。

extension AppDatabase {
    // MARK: - 观察

    /// 会话列表：按最后一条消息时间倒序，含未读数和草稿。没有消息的会话不出现。
    public func observeThreads() -> AsyncThrowingStream<[ThreadSummary], any Error> {
        observe(Self.fetchThreads)
    }

    /// 某个会话的消息：时间正序，同一毫秒内按入库顺序。
    public func observeMessages(peer: PeerID) -> AsyncThrowingStream<[Message], any Error> {
        observe { db in try Self.fetchMessages(peer: peer, db) }
    }

    /// 通话记录：开始时间倒序。
    public func observeCalls() -> AsyncThrowingStream<[CallRecord], any Error> {
        observe(Self.fetchCalls)
    }

    /// 未读短信总数（角标用）。
    public func observeUnreadMessageCount() -> AsyncThrowingStream<Int, any Error> {
        observe(Self.fetchUnreadMessageCount)
    }

    /// 还没看过的未接来电数（角标用）。
    public func observeUnseenMissedCallCount() -> AsyncThrowingStream<Int, any Error> {
        observe(Self.fetchUnseenMissedCallCount)
    }

    /// 缓存的网关状态；从没取到过时为 nil。
    public func observeGatewayStatus() -> AsyncThrowingStream<GatewayStatus?, any Error> {
        observe { db in try Meta.getJSON(GatewayStatus.self, MetaKey.gatewayStatus, db) }
    }

    /// 缓存的网关配置（SIP 密码已置空）；从没取到过时为 nil。
    public func observeGatewayConfig() -> AsyncThrowingStream<GatewayConfig?, any Error> {
        observe { db in try Meta.getJSON(GatewayConfig.self, MetaKey.gatewayConfig, db) }
    }

    private func observe<T: Sendable & Equatable>(
        _ fetch: @escaping @Sendable (Database) throws -> T
    ) -> AsyncThrowingStream<T, any Error> {
        let observation = ValueObservation.tracking(fetch).removeDuplicates()
        let writer = self.writer
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await value in observation.values(in: writer) {
                        continuation.yield(value)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - 一次性查询

    /// 当前的会话列表（与 `observeThreads()` 的值相同）。
    public func threads() async throws -> [ThreadSummary] {
        try await writer.read(Self.fetchThreads)
    }

    public func messages(peer: PeerID) async throws -> [Message] {
        try await writer.read { db in try Self.fetchMessages(peer: peer, db) }
    }

    public func calls() async throws -> [CallRecord] {
        try await writer.read(Self.fetchCalls)
    }

    public func unreadMessageCount() async throws -> Int {
        try await writer.read(Self.fetchUnreadMessageCount)
    }

    public func unseenMissedCallCount() async throws -> Int {
        try await writer.read(Self.fetchUnseenMissedCallCount)
    }

    public func message(id: String) async throws -> Message? {
        try await writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM message WHERE id = ?", arguments: [id]).map(Message.init(row:))
        }
    }

    public func call(id: String) async throws -> CallRecord? {
        try await writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM call WHERE id = ?", arguments: [id]).map(CallRecord.init(row:))
        }
    }

    /// 按正文搜索消息，新的在前。`%`、`_` 按字面匹配；ASCII 字母不分大小写。
    /// 空白关键字返回空数组。结果里的 `Message.peer` 就是所在会话。
    public func searchMessages(_ query: String, limit: Int = 50) async throws -> [Message] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, limit > 0 else { return [] }
        let pattern = "%" + Self.escapeLike(keyword) + "%"
        return try await writer.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM message WHERE body LIKE ? ESCAPE '\\' ORDER BY ts DESC, rid DESC LIMIT ?",
                arguments: [pattern, limit]
            ).map(Message.init(row:))
        }
    }

    static func escapeLike(_ s: String) -> String {
        var out = ""
        for ch in s {
            if ch == "\\" || ch == "%" || ch == "_" { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    // MARK: - 草稿

    public func draft(for peer: PeerID) async throws -> String? {
        try await writer.read { db in
            try String.fetchOne(db, sql: "SELECT body FROM draft WHERE peer = ?", arguments: [peer])
        }
    }

    /// 保存草稿。空串或只有空白等于删除。
    public func setDraft(_ text: String, for peer: PeerID, now: Date = Date()) async throws {
        let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        try await writer.write { db in
            if isEmpty {
                try db.execute(sql: "DELETE FROM draft WHERE peer = ?", arguments: [peer])
            } else {
                try db.execute(
                    sql: """
                        INSERT INTO draft (peer, body, updated_at) VALUES (?, ?, ?)
                        ON CONFLICT(peer) DO UPDATE SET body = excluded.body, updated_at = excluded.updated_at
                        """,
                    arguments: [peer, text, now.millisecondsSince1970])
            }
        }
    }

    // MARK: - SQL

    static func fetchThreads(_ db: Database) throws -> [ThreadSummary] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT m.*,
                    (SELECT COUNT(*) FROM message u
                        WHERE u.peer = m.peer AND u.direction = 'in' AND u.is_read = 0) AS unread_count,
                    d.body AS draft_body
                FROM message m
                LEFT JOIN draft d ON d.peer = m.peer
                WHERE m.rid = (
                    SELECT x.rid FROM message x WHERE x.peer = m.peer ORDER BY x.ts DESC, x.rid DESC LIMIT 1)
                ORDER BY m.ts DESC, m.rid DESC
                """)
        return rows.map { row in
            ThreadSummary(
                peer: row["peer"],
                lastMessage: Message(row: row),
                unreadCount: row["unread_count"],
                draft: row["draft_body"])
        }
    }

    static func fetchMessages(peer: PeerID, _ db: Database) throws -> [Message] {
        try Row.fetchAll(
            db, sql: "SELECT * FROM message WHERE peer = ? ORDER BY ts, rid", arguments: [peer]
        ).map(Message.init(row:))
    }

    static func fetchCalls(_ db: Database) throws -> [CallRecord] {
        try Row.fetchAll(db, sql: "SELECT * FROM call ORDER BY start_ts DESC, id").map(CallRecord.init(row:))
    }

    static func fetchUnreadMessageCount(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE direction = 'in' AND is_read = 0") ?? 0
    }

    static func fetchUnseenMissedCallCount(_ db: Database) throws -> Int {
        try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM call WHERE direction = 'in' AND result = 'missed' AND is_seen = 0") ?? 0
    }
}
