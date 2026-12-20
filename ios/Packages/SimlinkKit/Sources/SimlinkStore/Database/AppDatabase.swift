import Foundation
import GRDB
import SQLite3

/// 本地 SQLite 库：同步来的短信与通话记录、草稿、发件箱、待办操作队列、缓存的网关配置与状态。
///
/// 线程安全，可在任意并发上下文里共用一个实例。所有读写都是 async，不阻塞调用方线程。
public final class AppDatabase: Sendable {
    let writer: any DatabaseWriter
    /// 待办操作队列同一时刻只允许一个冲刷者，避免同一操作被重复提交、乱序。
    let operationGate = AsyncGate()

    /// 本地乐观插入、尚未被服务端确认的消息 ID 前缀。
    public static let localMessageIDPrefix = "local-"

    /// 打开（必要时创建）文件库。
    ///
    /// 用 WAL 和持久 WAL 文件，配合 `NSFileCoordinator` 打开，
    /// 以便以后通知扩展通过 App Group 共用同一个文件。
    /// 注意：GRDB 的观察只能看到本进程的写入，跨进程变更需要另行通知。
    public init(path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        var coordinatorError: NSError?
        var result: Result<DatabasePool, any Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url, options: .forMerging, error: &coordinatorError
        ) { url in
            result = Result { try Self.openPool(at: url.path) }
        }
        if let coordinatorError { throw coordinatorError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        writer = try result.get()
    }

    /// 内存库，测试和预览用。
    public static func inMemory() throws -> AppDatabase {
        var config = Configuration()
        config.label = "simlink.memory"
        let queue = try DatabaseQueue(configuration: config)
        try migrator.migrate(queue)
        return AppDatabase(writer: queue)
    }

    /// 进后台前调用：让所有用 `observesSuspensionNotifications` 打开的库放掉 SQLite 锁，
    /// 否则持锁被系统挂起会触发 0xDEAD10CC。挂起期间的读写会失败而不是阻塞。
    public static func suspendAll() {
        NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
    }

    /// 回到前台时调用，恢复 `suspendAll()` 挂起的库。
    public static func resumeAll() {
        NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
    }

    init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    private static func openPool(at path: String) throws -> DatabasePool {
        var config = Configuration()
        config.label = "simlink.db"
        // 别的进程在写时等一会儿，而不是立刻 SQLITE_BUSY。
        config.busyMode = .timeout(5)
        // App 被挂起前由 app 层调 `AppDatabase.suspendAll()`，避免 0xDEAD10CC。
        config.observesSuspensionNotifications = true
        config.prepareDatabase { db in
            guard !db.configuration.readonly else { return }
            // 持久 WAL：-wal/-shm 不随连接关闭而删除，只读进程（通知扩展）才能打开。
            var flag: CInt = 1
            let code = withUnsafeMutablePointer(to: &flag) {
                sqlite3_file_control(db.sqliteConnection, nil, SQLITE_FCNTL_PERSIST_WAL, $0)
            }
            guard code == SQLITE_OK else { throw DatabaseError(resultCode: ResultCode(rawValue: code)) }
        }
        let pool = try DatabasePool(path: path, configuration: config)
        try migrator.migrate(pool)
        if try pool.read(migrator.hasBeenSuperseded) {
            // 库比代码新（降级安装）：不要在旧 schema 上乱写。
            throw DatabaseError(resultCode: .SQLITE_CANTOPEN, message: "数据库版本比当前 app 新")
        }
        Log.database.info("database opened")
        return pool
    }
}

// MARK: - Schema

extension AppDatabase {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            // rid 只用于同一毫秒内的稳定排序：AUTOINCREMENT 保证单调，不受 VACUUM 影响。
            try db.create(table: "message") { t in
                t.autoIncrementedPrimaryKey("rid")
                t.column("id", .text).notNull().unique()
                t.column("peer", .text).notNull()
                t.column("direction", .text).notNull()
                t.column("body", .text).notNull()
                t.column("ts", .integer).notNull()
                t.column("status", .text).notNull()
                t.column("error", .text)
                t.column("is_read", .boolean).notNull()
                t.column("client_id", .text).unique()
                // 本地乐观插入、服务端还没确认的行。
                t.column("is_local", .boolean).notNull().defaults(to: false)
            }
            try db.create(index: "message_on_peer_ts", on: "message", columns: ["peer", "ts"])
            try db.create(index: "message_on_ts", on: "message", columns: ["ts"])

            try db.create(table: "call") { t in
                t.primaryKey("id", .text)
                t.column("peer", .text).notNull()
                t.column("direction", .text).notNull()
                t.column("start_ts", .integer).notNull()
                t.column("answer_ts", .integer)
                t.column("end_ts", .integer)
                t.column("result", .text)
                t.column("is_seen", .boolean).notNull()
            }
            try db.create(index: "call_on_start_ts", on: "call", columns: ["start_ts"])

            try db.create(table: "draft") { t in
                t.primaryKey("peer", .text)
                t.column("body", .text).notNull()
                t.column("updated_at", .integer).notNull()
            }

            try db.create(table: "meta") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }

            try db.create(table: "pending_op") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("kind", .text).notNull()
                t.column("payload", .text).notNull()
                t.column("created_at", .integer).notNull()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("last_error", .text)
            }
        }
        migrator.registerMigration("v2") { db in
            // 删掉的本地未确认发件。提交可能已被网关受理，确认或同步晚到时靠它识别，
            // 不再插回本地，改为让服务端也删掉（`server_id` 记下已经入队删除的那条）。
            try db.create(table: "local_tombstone") { t in
                t.primaryKey("client_id", .text)
                t.column("deleted_at", .integer).notNull()
                t.column("server_id", .text)
            }
        }
        return migrator
    }
}
