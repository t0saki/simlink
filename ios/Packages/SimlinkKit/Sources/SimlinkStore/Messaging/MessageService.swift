import Foundation

/// 发短信和各种写操作的入口。
///
/// 所有操作都先改本地库（界面通过 `AppDatabase` 的观察流立刻看到），再与网关通信：
/// - 发送带客户端生成的幂等键，超时重发不会让模块发出两条。
/// - 标已读、删除这类操作进持久化的待办队列，离线时不丢，联网后按序送达。
public actor MessageService {
    /// 发送前的校验错误。抛出时什么都没写进库。
    public enum ComposeError: Error, Hashable, Sendable {
        /// 正文为空或只有空白。
        case emptyBody
        /// 超过网关允许的长度（按 Unicode 标量计数，与服务端一致）。
        case tooLong(length: Int, limit: Int)
        /// 收件人没有号码可发（字母发件人、隐藏号码）。看起来像固话的照样发，以网关结果为准。
        case recipientNotTextable(Peer.Kind)
        /// 要重发的消息不存在。
        case messageNotFound
        /// 这条消息不需要也不能重发（比如已经发出去了）。
        case notRetryable
    }

    private let client: any GatewayClient
    private let database: AppDatabase
    private let makeClientID: @Sendable () -> String
    private let now: @Sendable () -> Date
    private let defaultMaxChars: Int
    /// 正在提交的发件，按 clientID。用来让重发、恢复与正在进行的提交合流。
    private var inFlight: [String: Task<Message?, Never>] = [:]
    /// `cancelAll()` 之后为 true：解除配对清库之后不能再有写入。
    private var isClosed = false

    /// - Parameters:
    ///   - makeClientID: 幂等键生成器，默认小写 UUID。
    ///   - now: 时钟，测试可注入。
    ///   - defaultMaxChars: 还没缓存到 `GatewayConfig` 时使用的长度上限。
    public init(
        client: any GatewayClient,
        database: AppDatabase,
        makeClientID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
        now: @escaping @Sendable () -> Date = { Date() },
        defaultMaxChars: Int = 1000
    ) {
        self.client = client
        self.database = database
        self.makeClientID = makeClientID
        self.now = now
        self.defaultMaxChars = defaultMaxChars
    }

    // MARK: - 发送

    /// 发一条短信，等到网关给出结果后返回库里的最终状态。
    ///
    /// 只有校验失败（`ComposeError`）和本地库错误会抛出；网关那边的失败体现在返回消息的
    /// `status == .failed` 和 `error` 上，同一条消息之后可以用 `retry(messageID:)` 重发。
    /// 正文首尾空白会被去掉。
    @discardableResult
    public func send(to peer: PeerID, body: String) async throws -> Message {
        let local = try await enqueue(to: peer, body: body)
        guard let clientID = local.clientID else { return local }
        return await awaitSubmission(clientID: clientID) ?? local
    }

    /// 和 `send` 一样，但本地行写好就返回，提交在后台继续。适合界面点"发送"后立刻清空输入框。
    @discardableResult
    public func enqueue(to peer: PeerID, body: String) async throws -> Message {
        try ensureOpen()
        let text = try await validate(peer: peer, body: body)
        let clientID = makeClientID()
        let local = try await database.insertLocalMessage(
            peer: peer, body: text, clientID: clientID, now: nowMillis)
        Log.outbox.info("queued message to \(peer.redacted, privacy: .public)")
        startSubmission(clientID: clientID, peer: peer, body: text)
        return local
    }

    /// 重发一条失败的消息。
    ///
    /// - 没送到网关的（`isUnconfirmed`）：复用原来的 clientID 重新提交，即使上次其实已被受理也不会发出两条。
    /// - 网关已受理但模块发送失败的：同一个 clientID 只会拿回同一条失败记录，
    ///   所以换新 clientID 作为一条新消息发出，并删除原来那条。
    @discardableResult
    public func retry(messageID: String) async throws -> Message {
        guard let message = try await database.message(id: messageID) else { throw ComposeError.messageNotFound }
        guard message.direction == .outgoing else { throw ComposeError.notRetryable }

        if message.isUnconfirmed, let clientID = message.clientID {
            if inFlight[clientID] != nil {
                return await awaitSubmission(clientID: clientID) ?? message
            }
            guard let requeued = try await database.requeueLocalMessage(clientID: clientID, now: nowMillis) else {
                throw ComposeError.messageNotFound
            }
            Log.outbox.info("retrying message to \(message.peer.redacted, privacy: .public)")
            startSubmission(clientID: clientID, peer: message.peer, body: message.body)
            return await awaitSubmission(clientID: clientID) ?? requeued
        }

        guard message.status == .failed else { throw ComposeError.notRetryable }
        let resent = try await send(to: message.peer, body: message.body)
        try await deleteMessage(id: message.id)
        return resent
    }

    /// 自动续传的期限：网关只承诺记住 client_id 至少 7 天（docs/api.md 3.4）。排队比这更久的发件用原 clientID
    /// 再提交，网关可能已经不认得它、当成新消息再发一次，所以不自动续传。
    static let resubmitWindow: Int64 = 7 * 24 * 3600 * 1000

    /// 启动时调用：把上次没等到结果就被杀掉的发件用原 clientID 再提交一次（幂等，安全）。
    /// 等这些提交都有了结果才返回。
    ///
    /// 排队超过 `resubmitWindow` 的不再自动提交：标为失败，提示"可能已经发出"，由用户决定要不要重发。
    public func resumeInterruptedSends() async {
        var pending: [Message]
        do {
            pending = try await database.interruptedLocalMessages()
        } catch {
            Log.outbox.error("load interrupted sends failed: \(String(describing: error), privacy: .public)")
            return
        }
        let cutoff = nowMillis - Self.resubmitWindow
        let expired = pending.filter { $0.timestamp < cutoff && $0.clientID.map { inFlight[$0] == nil } ?? false }
        if !expired.isEmpty {
            Log.outbox.info("not resuming \(expired.count, privacy: .public) sends queued too long ago")
            for message in expired {
                // 等库的间隙里用户可能已经手动重发了它：那次提交为准。
                guard let clientID = message.clientID, inFlight[clientID] == nil else { continue }
                _ = try? await database.failLocalMessage(clientID: clientID, reason: Self.queuedTooLongReason())
            }
            let expiredIDs = Set(expired.map(\.id))
            pending.removeAll { expiredIDs.contains($0.id) }
        }
        if !pending.isEmpty {
            Log.outbox.info("resuming \(pending.count, privacy: .public) interrupted sends")
        }
        for message in pending {
            guard let clientID = message.clientID else { continue }
            if inFlight[clientID] == nil {
                startSubmission(clientID: clientID, peer: message.peer, body: message.body)
            }
        }
        for message in pending {
            if let clientID = message.clientID {
                _ = await awaitSubmission(clientID: clientID)
            }
        }
    }

    private func validate(peer: PeerID, body: String) async throws -> String {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ComposeError.emptyBody }
        let recipient = Peer(peer)
        guard recipient.hasDialableNumber else { throw ComposeError.recipientNotTextable(recipient.kind) }
        let limit = (try? await database.gatewayConfig())?.limits.smsMaxChars ?? defaultMaxChars
        let length = text.unicodeScalars.count
        guard length <= limit else { throw ComposeError.tooLong(length: length, limit: limit) }
        return text
    }

    /// 测试用：等所有进行中的提交结束。
    func settle() async {
        for task in inFlight.values { _ = await task.value }
    }

    /// 解除配对时调用：取消进行中的提交并等它们收尾，之后不再发起新的提交。
    /// 返回后这个对象不会再写库，调用方可以放心清库。
    public func cancelAll() async {
        isClosed = true
        let tasks = Array(inFlight.values)
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.value }
    }

    private func startSubmission(clientID: String, peer: PeerID, body: String) {
        // 已关闭：本地行留着也会随清库删掉，不再联网。
        guard !isClosed else { return }
        inFlight[clientID] = Task { await self.submit(clientID: clientID, peer: peer, body: body) }
    }

    private func awaitSubmission(clientID: String) async -> Message? {
        guard let task = inFlight[clientID] else { return try? await database.message(clientID: clientID) }
        return await task.value
    }

    private func submit(clientID: String, peer: PeerID, body: String) async -> Message? {
        defer { inFlight[clientID] = nil }
        do {
            let server = try await client.sendMessage(to: peer, body: body, clientID: clientID)
            Log.outbox.info("message to \(peer.redacted, privacy: .public) accepted by gateway")
            let confirmed = try await database.confirmLocalMessage(clientID: clientID, with: server)
            if confirmed.enqueuedDelete {
                // 用户在发送途中删掉了它：短信已发出撤不回，但服务端记录要跟着删。
                Log.outbox.info("message deleted while sending, removing it on gateway")
                await flushPendingOperations()
            }
            return confirmed.message
        } catch is CancellationError {
            // 保持 queued，下次启动时恢复。
            return try? await database.message(clientID: clientID)
        } catch {
            let reason = Self.failureReason(for: error)
            let label = (error as? GatewayError)?.logLabel ?? "local"
            Log.outbox.error("message to \(peer.redacted, privacy: .public) failed: \(label, privacy: .public)")
            return try? await database.failLocalMessage(clientID: clientID, reason: reason)
        }
    }

    /// 发送失败时写进 `Message.error` 的可读原因。按失败那一刻的界面语言生成，存进本地库后不再随语言变。
    ///
    /// 认识的错误码用 app 自己的说法；不认识的才用服务端的 `message`（docs/api.md 1.4）。
    public static func failureReason(for error: any Error, in language: AppLanguage = .current) -> String {
        guard let error = error as? GatewayError else { return localized("发送失败，请稍后重试", in: language) }
        switch error {
        case .modemOffline: return localized("模块现在不在线", in: language)
        case .transport: return localized("网络不通，连不上网关", in: language)
        case .busy: return localized("模块正忙，请稍后重试", in: language)
        case .unauthorized: return localized("设备授权已失效，需要重新配对", in: language)
        case .server(let status, let code, let message):
            if let known = GatewayError.message(forCode: code, in: language) { return known }
            return message.isEmpty ? localized("网关出错（\(status)）", in: language) : message
        case .decoding: return localized("网关的响应无法识别", in: language)
        case .cursorExpired: return localized("发送失败，请稍后重试", in: language)
        }
    }

    /// 排队太久、不再自动续传的发件写进 `Message.error` 的原因。
    static func queuedTooLongReason(in language: AppLanguage = .current) -> String {
        localized("排队太久，可能已经发出；需要的话请重发", in: language)
    }

    // MARK: - 其他写操作

    /// 把会话里的来信全部标为已读。没有未读时什么也不做。
    ///
    /// 这一组写操作都是本地立即生效，然后尝试立刻送达网关；送不到就留在待办队列里，
    /// 由下次同步前的冲刷或再次调用时补发。网关错误不会抛出，只有本地库错误会。
    public func markThreadRead(peer: PeerID) async throws {
        try ensureOpen()
        guard try await database.markThreadReadLocally(peer: peer, now: nowMillis) else { return }
        await flushPendingOperations()
    }

    public func deleteMessage(id: String) async throws {
        try ensureOpen()
        guard try await database.deleteMessageLocally(id: id, now: nowMillis) else { return }
        await flushPendingOperations()
    }

    /// 删除整个会话，连同草稿和本地未发出的消息。
    /// 服务端只删到本地见过的最后一条为止，离线期间之后又收发的消息不受影响。
    public func deleteThread(peer: PeerID) async throws {
        try ensureOpen()
        guard try await database.deleteThreadLocally(peer: peer, now: nowMillis) else { return }
        await flushPendingOperations()
    }

    /// 把所有未接来电标为已看（打开通话记录时调用）。
    public func markMissedCallsSeen() async throws {
        try ensureOpen()
        guard try await database.markCallsSeenLocally(now: nowMillis) else { return }
        await flushPendingOperations()
    }

    /// 按顺序把待办队列送到网关。`SyncEngine` 每次同步前也会调用。
    @discardableResult
    public func flushPendingOperations() async -> PendingFlushResult {
        await PendingOperationRunner(client: client, database: database).flush()
    }

    private var nowMillis: Int64 { now().millisecondsSince1970 }

    /// 关闭之后的写操作一律当作已取消，免得清库之后又写回数据。
    private func ensureOpen() throws {
        if isClosed { throw CancellationError() }
    }
}
