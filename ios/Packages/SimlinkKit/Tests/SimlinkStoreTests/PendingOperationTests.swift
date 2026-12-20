import Foundation
import Testing
@testable import SimlinkStore

@Suite("乐观写操作与待办队列", .timeLimit(.minutes(1)))
struct PendingOperationTests {
    let db: AppDatabase
    let gateway = FakeGateway()

    init() throws {
        db = try AppDatabase.inMemory()
    }

    var service: MessageService {
        MessageService(client: gateway, database: db, now: { fixedNow })
    }

    @Test func markReadOfflineIsKeptAndReplayed() async throws {
        try await db.apply(page([
            .messageUpsert(incoming("a", ts: 10)),
            .messageUpsert(incoming("b", ts: 20)),
        ]))
        let service = self.service
        await gateway.setOperationErrors([.transport("offline")])
        try await service.markThreadRead(peer: mom)

        // 本地立即生效，操作留在队列里。
        #expect(try await db.unreadMessageCount() == 0)
        #expect(try await db.pendingOperationCount() == 1)

        // 送达之前，同步带来的旧状态不能把已读冲掉。
        try await db.apply(page([.messageUpsert(incoming("a", ts: 10, read: false))], firstSeq: 3))
        #expect(try await db.unreadMessageCount() == 0)
        // 之后新来的消息照常是未读。
        try await db.apply(page([.messageUpsert(incoming("c", ts: 30))], firstSeq: 4))
        #expect(try await db.unreadMessageCount() == 1)

        // 联网后重放。
        #expect(await service.flushPendingOperations() == .drained)
        #expect(await gateway.operationCalls == ["read:\(mom):20", "read:\(mom):20"])
        #expect(try await db.pendingOperationCount() == 0)
    }

    @Test func nothingToMarkEnqueuesNothing() async throws {
        try await db.apply(page([.messageUpsert(incoming("a", ts: 10, read: true))]))
        try await service.markThreadRead(peer: mom)
        try await service.markMissedCallsSeen()
        try await service.deleteMessage(id: "nope")
        #expect(await gateway.operationCalls.isEmpty)
        #expect(try await db.pendingOperationCount() == 0)
    }

    @Test func queueKeepsOrderAndStopsAtRetryableError() async throws {
        try await db.apply(page([
            .messageUpsert(incoming("a", ts: 10)),
            .messageUpsert(incoming("b", peer: bank, ts: 20)),
        ]))
        let service = self.service
        await gateway.setOperationErrors([.modemOffline, .modemOffline])
        try await service.markThreadRead(peer: mom)
        // 第一个操作还卡着：第二个不能越过它。
        try await service.deleteMessage(id: "b")
        #expect(await gateway.operationCalls == ["read:\(mom):10", "read:\(mom):10"])
        #expect(try await db.pendingOperationCount() == 2)
        #expect(try await db.message(id: "b") == nil)

        #expect(await service.flushPendingOperations() == .drained)
        #expect(await gateway.operationCalls.suffix(2) == ["read:\(mom):10", "delete:b"])
    }

    @Test func notFoundIsTreatedAsDone() async throws {
        try await db.apply(page([.messageUpsert(incoming("a", ts: 10))]))
        await gateway.setOperationErrors([.server(status: 404, code: "not_found", message: "")])
        try await service.deleteMessage(id: "a")
        #expect(try await db.pendingOperationCount() == 0)
        #expect(try await db.needsFullResync() == false)
    }

    @Test func rejectedOperationIsDroppedWithoutResync() async throws {
        try await db.apply(page([
            .messageUpsert(incoming("a", ts: 10)),
            .messageUpsert(incoming("b", peer: bank, ts: 20)),
        ]))
        _ = try await db.markThreadReadLocally(peer: mom, now: 1)
        _ = try await db.deleteMessageLocally(id: "b", now: 2)
        await gateway.setOperationErrors([.server(status: 400, code: "bad_request", message: "")])
        // 400：这一条丢掉，后面的照常送出；不为它整库重拉。
        #expect(await service.flushPendingOperations() == .drained)
        #expect(await gateway.operationCalls == ["read:\(mom):10", "delete:b"])
        #expect(try await db.pendingOperationCount() == 0)
        #expect(try await db.needsFullResync() == false)
    }

    @Test func serverErrorsAreRetriedUpToCapThenDropped() async throws {
        try await db.apply(page([
            .messageUpsert(incoming("a", ts: 10)),
            .messageUpsert(incoming("b", peer: bank, ts: 20)),
        ]))
        _ = try await db.markThreadReadLocally(peer: mom, now: 1)
        _ = try await db.deleteMessageLocally(id: "b", now: 2)
        let cap = PendingOperationRunner.maxServerFailures
        // 500 和 429 交替出现也是连续失败；中间夹的传输层失败不计数。
        var errors: [GatewayError?] = []
        for i in 0..<cap {
            errors.append(.server(status: i.isMultiple(of: 2) ? 500 : 429, code: "x", message: ""))
            if i == 3 { errors.append(.transport("offline")) }
        }
        await gateway.setOperationErrors(errors)
        let service = self.service
        for _ in 0..<cap {
            guard case .stalled = await service.flushPendingOperations() else {
                Issue.record("还没到上限就不再重试了")
                return
            }
        }
        #expect(try await db.pendingOperationCount() == 2)
        #expect(try await db.needsFullResync() == false)

        // 第 cap 次 5xx/429：放弃这条，后面那条送达，并要求全量重同步。
        #expect(await service.flushPendingOperations() == .drained)
        let calls = await gateway.operationCalls
        #expect(calls.filter { $0.hasPrefix("read:") }.count == cap + 1)
        #expect(calls.last == "delete:b")
        #expect(try await db.pendingOperationCount() == 0)
        #expect(try await db.needsFullResync())
    }

    @Test(arguments: [
        GatewayError.transport("offline"), .modemOffline, .busy, .server(status: 408, code: "timeout", message: ""),
    ])
    func temporaryErrorsRetryWithoutLimit(_ error: GatewayError) async throws {
        try await db.apply(page([.messageUpsert(incoming("a", ts: 10))]))
        _ = try await db.markThreadReadLocally(peer: mom, now: 1)
        let rounds = PendingOperationRunner.maxServerFailures * 3
        await gateway.setOperationErrors(Array(repeating: error, count: rounds))
        let service = self.service
        for _ in 0..<rounds {
            #expect(await service.flushPendingOperations() == .stalled(error))
        }
        #expect(try await db.pendingOperationCount() == 1)
        #expect(await service.flushPendingOperations() == .drained)
        #expect(try await db.needsFullResync() == false)
    }

    @Test func dispositionTable() {
        typealias D = PendingOperationRunner.Disposition
        let cap = PendingOperationRunner.maxServerFailures
        #expect(D(.unauthorized, attempts: 0) == .halt)
        #expect(D(.server(status: 503, code: "x", message: ""), attempts: cap - 2) == .retryLater(counts: true))
        #expect(D(.server(status: 503, code: "x", message: ""), attempts: cap - 1) == .drop)
        #expect(D(.server(status: 429, code: "rate_limited", message: ""), attempts: 0) == .retryLater(counts: true))
        #expect(D(.server(status: 408, code: "x", message: ""), attempts: 99) == .retryLater(counts: false))
        #expect(D(.transport("x"), attempts: 99) == .retryLater(counts: false))
        #expect(D(.server(status: 404, code: "not_found", message: ""), attempts: 0) == .alreadyDone)
        #expect(D(.server(status: 400, code: "bad_request", message: ""), attempts: 0) == .reject)
        #expect(D(.server(status: 409, code: "conflict", message: ""), attempts: 0) == .reject)
        #expect(D(.decoding("x"), attempts: 0) == .drop)
    }

    @Test func unauthorizedKeepsQueue() async throws {
        try await db.apply(page([.messageUpsert(incoming("a", ts: 10))]))
        await gateway.setOperationErrors([.unauthorized])
        try await service.markThreadRead(peer: mom)
        #expect(try await db.pendingOperationCount() == 1)
    }

    @Test func deletedThreadStaysDeletedUntilDelivered() async throws {
        try await db.apply(page([
            .messageUpsert(incoming("a", ts: 10)),
            .messageUpsert(outgoing("b", ts: 20)),
        ]))
        try await db.setDraft("草稿", for: mom)
        let service = self.service
        await gateway.setOperationErrors([.transport("offline")])
        try await service.deleteThread(peer: mom)
        #expect(try await db.threads().isEmpty)
        #expect(try await db.draft(for: mom) == nil)

        // 同步把旧消息又带回来：叠加的删除仍然生效；删除之后的新消息正常显示。
        try await db.apply(page([
            .messageUpsert(incoming("a", ts: 10)),
            .messageUpsert(incoming("c", ts: 30)),
        ], firstSeq: 3))
        #expect(try await db.messages(peer: mom).map(\.id) == ["c"])

        #expect(await service.flushPendingOperations() == .drained)
        // 界限是删除时本地见过的最后一条（b，ts 20），不含之后才同步到的 c。
        #expect(await gateway.operationCalls.last == "deleteThread:\(mom):20")
    }

    @Test func deletingUnconfirmedMessageIsLocalOnly() async throws {
        let local = try await db.insertLocalMessage(peer: mom, body: "x", clientID: "k", now: 1)
        _ = try await db.failLocalMessage(clientID: "k", reason: "网络不通")
        try await service.deleteMessage(id: local.id)
        #expect(try await db.message(id: local.id) == nil)
        #expect(await gateway.operationCalls.isEmpty)
        #expect(try await db.tombstoneCount() == 1)
    }

    // MARK: - 删除发送中的消息（墓碑）

    @Test func deletingWhileSendingDeletesOnGatewayToo() async throws {
        let service = self.service
        let gate = Latch()
        await gateway.setSendGate(gate)
        var entered = gateway.sendEntered.makeAsyncIterator()
        let local = try await service.enqueue(to: mom, body: "撤回")
        _ = await entered.next()

        try await service.deleteMessage(id: local.id)
        #expect(try await db.messages(peer: mom).isEmpty)

        await gate.open()
        await service.settle()
        // 网关已受理：本地不能再冒出来，服务端那条也要删掉。
        #expect(try await db.messages(peer: mom).isEmpty)
        #expect(await gateway.operationCalls == ["delete:m_1"])
        #expect(try await db.pendingOperationCount() == 0)

        // 之后同步带来同一 client_id 的状态更新，也不再插回。
        try await db.apply(page([.messageUpsert(outgoing("m_1", ts: 5, status: .sent, clientID: local.clientID))]))
        #expect(try await db.messages(peer: mom).isEmpty)
        #expect(try await db.pendingOperationCount() == 0)
    }

    @Test func deletingThreadWhileSendingDeletesOnGatewayToo() async throws {
        let service = self.service
        let gate = Latch()
        await gateway.setSendGate(gate)
        var entered = gateway.sendEntered.makeAsyncIterator()
        _ = try await service.enqueue(to: friend, body: "只有这一条")
        _ = await entered.next()

        try await service.deleteThread(peer: friend)
        #expect(try await db.threads().isEmpty)

        await gate.open()
        await service.settle()
        #expect(try await db.threads().isEmpty)
        #expect(await gateway.operationCalls == ["delete:m_1"])
    }

    @Test func deletedFailedMessageStaysDeletedWhenSyncBringsItBack() async throws {
        // 超时标了失败，其实网关已经受理。
        let local = try await db.insertLocalMessage(peer: mom, body: "x", clientID: "k", now: 1)
        _ = try await db.failLocalMessage(clientID: "k", reason: "网络不通")
        try await service.deleteMessage(id: local.id)

        try await db.apply(page([.messageUpsert(outgoing("m_srv", ts: 50, status: .sending, clientID: "k"))]))
        #expect(try await db.messages(peer: mom).isEmpty)
        #expect(try await db.pendingOperationCount() == 1)
        // 后续状态更新、410 后从头重放都不能让它回来，也不重复入队。
        try await db.apply(page([.messageUpsert(outgoing("m_srv", ts: 50, status: .sent, clientID: "k"))], firstSeq: 2))
        try await db.resetAll()
        #expect(try await db.tombstoneCount() == 1)
        try await db.apply(page([.messageUpsert(outgoing("m_srv", ts: 50, status: .sent, clientID: "k"))]))
        #expect(try await db.messages(peer: mom).isEmpty)
        #expect(try await db.pendingOperationCount() == 1)

        #expect(await service.flushPendingOperations() == .drained)
        #expect(await gateway.operationCalls.last == "delete:m_srv")
    }

    @Test func tombstonesExpireAfterSevenDays() async throws {
        let local = try await db.insertLocalMessage(peer: mom, body: "x", clientID: "k", now: 1_000)
        _ = try await db.deleteMessageLocally(id: local.id, now: 1_000)
        #expect(try await db.tombstoneCount() == 1)
        _ = try await db.insertLocalMessage(peer: mom, body: "y", clientID: "k2", now: 1_000 + AppDatabase.tombstoneLifetime)
        #expect(try await db.tombstoneCount() == 1)
        _ = try await db.insertLocalMessage(peer: mom, body: "z", clientID: "k3", now: 1_001 + AppDatabase.tombstoneLifetime)
        #expect(try await db.tombstoneCount() == 0)
    }

    @Test func markMissedCallsSeen() async throws {
        try await db.apply(page([
            .callUpsert(missedCall("c1", start: 100)),
            .callUpsert(missedCall("c2", start: 200)),
            .callUpsert(missedCall("c3", start: 50, seen: true)),
        ]))
        let service = self.service
        await gateway.setOperationErrors([.transport("offline")])
        try await service.markMissedCallsSeen()
        #expect(try await db.unseenMissedCallCount() == 0)

        // 送达前同步回来的旧状态不影响角标。
        try await db.apply(page([.callUpsert(missedCall("c1", start: 100, seen: false))], firstSeq: 4))
        #expect(try await db.unseenMissedCallCount() == 0)

        #expect(await service.flushPendingOperations() == .drained)
        #expect(await gateway.operationCalls == ["seen:200", "seen:200"])
    }

    @Test func pendingQueueSurvivesReopen() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("simlink-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("db.sqlite").path

        do {
            let fileDB = try AppDatabase(path: path)
            try await fileDB.apply(page([.messageUpsert(incoming("a", ts: 10))]))
            await gateway.setOperationErrors([.transport("offline")])
            try await MessageService(client: gateway, database: fileDB).markThreadRead(peer: mom)
        }
        let reopened = try AppDatabase(path: path)
        #expect(try await reopened.pendingOperationCount() == 1)
        #expect(try await reopened.unreadMessageCount() == 0)
        #expect(await MessageService(client: gateway, database: reopened).flushPendingOperations() == .drained)
        #expect(await gateway.operationCalls == ["read:\(mom):10", "read:\(mom):10"])
    }
}
