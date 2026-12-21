import Foundation
import GRDB
import Testing
@testable import SimlinkStore

@Suite("应用同步页")
struct SyncApplyTests {
    let db: AppDatabase

    init() throws {
        db = try AppDatabase.inMemory()
    }

    /// 同一页应用两次，结果与应用一次相同。
    private func applyTwiceAndCompare(_ p: SyncPage) async throws {
        try await db.apply(p)
        let once = try await (db.threads(), db.calls(), db.cursor())
        try await db.apply(p)
        let twice = try await (db.threads(), db.calls(), db.cursor())
        #expect(once.0 == twice.0)
        #expect(once.1 == twice.1)
        #expect(once.2 == twice.2)
    }

    @Test func messageUpsertInsertsAndOverwritesByID() async throws {
        try await applyTwiceAndCompare(page([.messageUpsert(outgoing("m1", ts: 10, status: .queued))]))
        try await db.apply(page([.messageUpsert(outgoing("m1", ts: 10, status: .sent))], firstSeq: 2))
        let messages = try await db.messages(peer: mom)
        #expect(messages.count == 1)
        #expect(messages.first?.status == .sent)
        #expect(try await db.cursor() == "2")
    }

    @Test func messageDelete() async throws {
        try await db.apply(page([.messageUpsert(incoming("m1", ts: 10)), .messageUpsert(incoming("m2", ts: 20))]))
        try await applyTwiceAndCompare(page([.messageDelete(id: "m1")], firstSeq: 3))
        #expect(try await db.messages(peer: mom).map(\.id) == ["m2"])
        // 删一条不存在的消息不报错。
        try await db.apply(page([.messageDelete(id: "nope")], firstSeq: 4))
    }

    @Test func threadReadMarksOnlyIncomingUpToTimestamp() async throws {
        try await db.apply(page([
            .messageUpsert(incoming("a", ts: 10)),
            .messageUpsert(incoming("b", ts: 20)),
            .messageUpsert(incoming("c", ts: 30)),
            .messageUpsert(incoming("x", peer: bank, ts: 15)),
        ]))
        try await applyTwiceAndCompare(page([.threadRead(peer: mom, upToTimestamp: 20)], firstSeq: 5))
        let read = try await db.messages(peer: mom).map(\.isRead)
        #expect(read == [true, true, false])
        #expect(try await db.message(id: "x")?.isRead == false)
        #expect(try await db.unreadMessageCount() == 2)
    }

    @Test func threadDeleteRemovesSyncedMessagesButKeepsDraftAndOutbox() async throws {
        try await db.apply(page([.messageUpsert(incoming("a", ts: 10)), .messageUpsert(incoming("b", peer: bank, ts: 11))]))
        try await db.setDraft("写到一半", for: mom)
        let local = try await db.insertLocalMessage(peer: mom, body: "发送中", clientID: "c1", now: 12)
        try await applyTwiceAndCompare(page([.threadDelete(peer: mom, upToTimestamp: 10)], firstSeq: 3))
        #expect(try await db.messages(peer: mom).map(\.id) == [local.id])
        #expect(try await db.draft(for: mom) == "写到一半")
        #expect(try await db.message(id: "b") != nil)
    }

    @Test func threadDeleteKeepsMessagesNewerThanUpperBound() async throws {
        // 离线删了会话又发了新消息，删除晚到：只删界限以内的。
        try await db.apply(page([
            .messageUpsert(incoming("a", ts: 10)),
            .messageUpsert(outgoing("b", ts: 20)),
            .messageUpsert(outgoing("c", ts: 30)),
        ]))
        try await applyTwiceAndCompare(page([.threadDelete(peer: mom, upToTimestamp: 20)], firstSeq: 4))
        #expect(try await db.messages(peer: mom).map(\.id) == ["c"])
    }

    @Test func callUpsert() async throws {
        let ringing = CallRecord(id: "c1", peer: mom, direction: .incoming, startTimestamp: 100, isSeen: false)
        try await applyTwiceAndCompare(page([.callUpsert(ringing)]))
        #expect(try await db.call(id: "c1")?.isLive == true)
        var ended = ringing
        ended.result = .missed
        ended.endTimestamp = 200
        try await db.apply(page([.callUpsert(ended)], firstSeq: 2))
        #expect(try await db.call(id: "c1") == ended)
        #expect(try await db.unseenMissedCallCount() == 1)
    }

    @Test func unknownEventIsSkippedButCursorAdvances() async throws {
        try await applyTwiceAndCompare(page([.unknown(type: "rcs.upsert")]))
        #expect(try await db.cursor() == "1")
        #expect(try await db.threads().isEmpty)
    }

    @Test func cursorStartsAtInitialAndFollowsNext() async throws {
        #expect(try await db.cursor() == SyncPage.initialCursor)
        try await db.apply(SyncPage(events: [], next: "abc", hasMore: false))
        #expect(try await db.cursor() == "abc")
    }

    @Test func clientIDReconciliationReplacesLocalRowInPlace() async throws {
        try await db.apply(page([.messageUpsert(incoming("a", ts: 10))]))
        let local = try await db.insertLocalMessage(peer: mom, body: "你好", clientID: "cid-1", now: 20)
        try await db.apply(page([.messageUpsert(incoming("b", ts: 20))], firstSeq: 2))
        #expect(local.isUnconfirmed)

        // 服务端时间戳与本地相同：确认后仍排在原来的位置（同毫秒按入库顺序）。
        let server = outgoing("m9", ts: 20, status: .sent, body: "你好", clientID: "cid-1")
        try await applyTwiceAndCompare(page([.messageUpsert(server)], firstSeq: 3))
        let ids = try await db.messages(peer: mom).map(\.id)
        #expect(ids == ["a", "m9", "b"])
        #expect(try await db.message(id: local.id) == nil)
        #expect(try await db.message(id: "m9")?.isUnconfirmed == false)
    }

    @Test func clientIDReconciliationWhenServerRowAlreadyPresent() async throws {
        let server = outgoing("m9", ts: 20, status: .queued, clientID: "cid-1")
        try await db.apply(page([.messageUpsert(server)]))
        // 极端情况：本地行在服务端行之后才出现（例如恢复时）。不能违反 client_id 唯一约束。
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE message SET client_id = NULL WHERE id = 'm9'")
        }
        _ = try await db.insertLocalMessage(peer: mom, body: "去信", clientID: "cid-1", now: 21)
        try await db.apply(page([.messageUpsert(outgoing("m9", ts: 20, status: .sent, clientID: "cid-1"))], firstSeq: 2))
        let messages = try await db.messages(peer: mom)
        #expect(messages.map(\.id) == ["m9"])
        #expect(messages.first?.status == .sent)
    }

    @Test func pageIsAtomic() async throws {
        try await db.apply(page([.messageUpsert(incoming("a", ts: 10))]))
        // 让第二个事件写库失败。
        try await db.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER boom BEFORE INSERT ON call WHEN NEW.id = 'boom'
                BEGIN SELECT RAISE(ABORT, 'boom'); END
                """)
        }
        let bad = page([
            .messageUpsert(incoming("b", ts: 20)),
            .callUpsert(missedCall("boom", start: 30)),
        ], firstSeq: 2)
        await #expect(throws: DatabaseError.self) { try await db.apply(bad) }
        #expect(try await db.cursor() == "1")
        #expect(try await db.message(id: "b") == nil)
    }

    @Test func expectedCursorMismatchSkipsPage() async throws {
        try await db.apply(page([.messageUpsert(incoming("a", ts: 10))]))
        let applied = try await db.apply(
            page([.messageUpsert(incoming("b", ts: 20))], firstSeq: 2), expectedCursor: "0", resetFirst: false)
        #expect(!applied)
        #expect(try await db.message(id: "b") == nil)
        #expect(try await db.cursor() == "1")
    }

    @Test func resetAllKeepsDraftsAndOutbox() async throws {
        try await db.apply(page([.messageUpsert(incoming("a", ts: 10)), .callUpsert(missedCall("c", start: 5))]))
        try await db.setDraft("草稿", for: mom)
        try await db.saveGatewayConfig(sampleConfig(maxChars: 70))
        let local = try await db.insertLocalMessage(peer: friend, body: "x", clientID: "k", now: 11)

        try await db.resetAll()
        #expect(try await db.cursor() == SyncPage.initialCursor)
        #expect(try await db.calls().isEmpty)
        #expect(try await db.message(id: "a") == nil)
        #expect(try await db.draft(for: mom) == "草稿")
        #expect(try await db.message(id: local.id) != nil)
        #expect(try await db.gatewayConfig()?.limits.smsMaxChars == 70)
    }

    @Test func resetFirstHappensInsideTheSameTransaction() async throws {
        try await db.apply(page([.messageUpsert(incoming("old", ts: 10))]))
        let fresh = page([.messageUpsert(incoming("new", ts: 20))])
        #expect(try await db.apply(fresh, expectedCursor: nil, resetFirst: true))
        #expect(try await db.messages(peer: mom).map(\.id) == ["new"])
        #expect(try await db.cursor() == "1")
    }

    @Test func wipeDeletesEverything() async throws {
        try await db.apply(page([.messageUpsert(incoming("a", ts: 10)), .callUpsert(missedCall("c", start: 5))]))
        try await db.setDraft("草稿", for: mom)
        try await db.saveGatewayStatus(GatewayStatus(modem: ModemStatus(online: true), serverTimestamp: 1, version: "v"))
        _ = try await db.markThreadReadLocally(peer: mom, now: 1)
        try await db.wipe()
        #expect(try await db.threads().isEmpty)
        #expect(try await db.calls().isEmpty)
        #expect(try await db.draft(for: mom) == nil)
        #expect(try await db.gatewayStatus() == nil)
        #expect(try await db.pendingOperationCount() == 0)
        #expect(try await db.cursor() == SyncPage.initialCursor)
    }

    @Test func configCacheDropsSIPPassword() async throws {
        try await db.saveGatewayConfig(sampleConfig(maxChars: 500))
        let cached = try #require(try await db.gatewayConfig())
        #expect(cached.sip?.password.isEmpty == true)
        #expect(cached.limits.smsMaxChars == 500)
    }

    @Test func modemEventUpdatesCachedStatus() async throws {
        try await db.saveModemStatus(ModemStatus(online: false), now: fixedNow)
        #expect(try await db.gatewayStatus()?.modem.online == false)
        try await db.saveGatewayStatus(
            GatewayStatus(modem: ModemStatus(online: true), smsStorage: .init(used: 1, total: 50), serverTimestamp: 9, version: "v1"))
        try await db.saveModemStatus(ModemStatus(online: true, signalBars: 2), now: fixedNow)
        let status = try #require(try await db.gatewayStatus())
        #expect(status.modem.signalBars == 2)
        #expect(status.version == "v1")
        #expect(status.smsStorage?.total == 50)
    }
}
