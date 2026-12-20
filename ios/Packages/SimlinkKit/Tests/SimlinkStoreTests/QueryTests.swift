import Foundation
import Testing
@testable import SimlinkStore

@Suite("聚合、查询与观察", .timeLimit(.minutes(1)))
struct QueryTests {
    let db: AppDatabase

    init() throws {
        db = try AppDatabase.inMemory()
    }

    @Test func threadsAggregateUnreadAndDraftNewestFirst() async throws {
        try await db.apply(page([
            .messageUpsert(incoming("a1", peer: mom, ts: 100, read: true)),
            .messageUpsert(incoming("a2", peer: mom, ts: 300)),
            .messageUpsert(outgoing("a3", peer: mom, ts: 400)),
            .messageUpsert(incoming("b1", peer: bank, ts: 200)),
            .messageUpsert(incoming("b2", peer: bank, ts: 500)),
            .messageUpsert(incoming("c1", peer: friend, ts: 50, read: true)),
        ]))
        try await db.setDraft("回头说", for: friend)

        let threads = try await db.threads()
        #expect(threads.map(\.peer) == [bank, mom, friend])
        #expect(threads.map(\.lastMessage.id) == ["b2", "a3", "c1"])
        #expect(threads.map(\.unreadCount) == [2, 1, 0])
        #expect(threads.map(\.draft) == [nil, nil, "回头说"])
        #expect(try await db.unreadMessageCount() == 3)
    }

    @Test func messagesWithSameTimestampKeepInsertionOrder() async throws {
        try await db.apply(page([
            .messageUpsert(incoming("z", ts: 100)),
            .messageUpsert(incoming("a", ts: 100)),
            .messageUpsert(incoming("m", ts: 50)),
        ]))
        #expect(try await db.messages(peer: mom).map(\.id) == ["m", "z", "a"])
        // 同毫秒的最后一条是后入库的那条。
        #expect(try await db.threads().first?.lastMessage.id == "a")
    }

    @Test func callsNewestFirst() async throws {
        try await db.apply(page([
            .callUpsert(missedCall("c1", start: 100)),
            .callUpsert(missedCall("c2", start: 300, seen: true)),
            .callUpsert(missedCall("c3", start: 200)),
        ]))
        #expect(try await db.calls().map(\.id) == ["c2", "c3", "c1"])
        #expect(try await db.unseenMissedCallCount() == 2)
    }

    @Test func draftsEmptyStringDeletes() async throws {
        #expect(try await db.draft(for: mom) == nil)
        try await db.setDraft("你好", for: mom)
        #expect(try await db.draft(for: mom) == "你好")
        try await db.setDraft("你好呀", for: mom)
        #expect(try await db.draft(for: mom) == "你好呀")
        try await db.setDraft("", for: mom)
        #expect(try await db.draft(for: mom) == nil)
        try await db.setDraft("x", for: mom)
        try await db.setDraft("  \n", for: mom)
        #expect(try await db.draft(for: mom) == nil)
    }

    @Test func searchEscapesWildcards() async throws {
        try await db.apply(page([
            .messageUpsert(incoming("p", peer: bank, ts: 1, body: "本月优惠 50% 返现")),
            .messageUpsert(incoming("q", peer: bank, ts: 2, body: "本月优惠 50 元")),
            .messageUpsert(incoming("u", peer: mom, ts: 3, body: "文件名 a_b.txt")),
            .messageUpsert(incoming("v", peer: mom, ts: 4, body: "文件名 axb.txt")),
            .messageUpsert(incoming("w", peer: friend, ts: 5, body: #"路径 C:\temp"#)),
            .messageUpsert(incoming("k", peer: friend, ts: 6, body: "Your Apple code is 640271")),
        ]))
        #expect(try await db.searchMessages("50%").map(\.id) == ["p"])
        #expect(try await db.searchMessages("a_b").map(\.id) == ["u"])
        #expect(try await db.searchMessages(#"C:\t"#).map(\.id) == ["w"])
        #expect(try await db.searchMessages("优惠").map(\.id) == ["q", "p"])
        #expect(try await db.searchMessages("apple").map(\.peer) == [friend])
        #expect(try await db.searchMessages("优惠", limit: 1).map(\.id) == ["q"])
        #expect(try await db.searchMessages("  ").isEmpty)
        #expect(try await db.searchMessages("%").isEmpty == false)
        #expect(try await db.searchMessages("_").map(\.id) == ["u"])
    }

    @Test func singleLookups() async throws {
        try await db.apply(page([.messageUpsert(incoming("a", ts: 1)), .callUpsert(missedCall("c", start: 2))]))
        #expect(try await db.message(id: "a")?.peer == mom)
        #expect(try await db.message(id: "zz") == nil)
        #expect(try await db.call(id: "c")?.isMissed == true)
        #expect(try await db.call(id: "zz") == nil)
    }

    // MARK: - 观察

    @Test func threadObservationEmitsAfterChanges() async throws {
        let stream = db.observeThreads()
        _ = try await firstValue(in: stream) { $0.isEmpty }

        try await db.apply(page([.messageUpsert(incoming("a", ts: 1))]))
        let one = try await firstValue(in: stream) { $0.count == 1 }
        #expect(one.first?.unreadCount == 1)

        try await db.setDraft("草稿", for: mom)
        let drafted = try await firstValue(in: stream) { $0.first?.draft != nil }
        #expect(drafted.first?.draft == "草稿")

        try await db.apply(page([.threadRead(peer: mom, upToTimestamp: 1)], firstSeq: 2))
        _ = try await firstValue(in: stream) { $0.first?.unreadCount == 0 }
    }

    @Test func messageObservationIsScopedToPeer() async throws {
        let stream = db.observeMessages(peer: bank)
        _ = try await firstValue(in: stream) { $0.isEmpty }
        try await db.apply(page([.messageUpsert(incoming("m", peer: mom, ts: 1))]))
        try await db.apply(page([.messageUpsert(incoming("b", peer: bank, ts: 2))], firstSeq: 2))
        let messages = try await firstValue(in: stream) { !$0.isEmpty }
        #expect(messages.map(\.id) == ["b"])
    }

    @Test func countObservations() async throws {
        let unread = db.observeUnreadMessageCount()
        let missed = db.observeUnseenMissedCallCount()
        _ = try await firstValue(in: unread) { $0 == 0 }
        _ = try await firstValue(in: missed) { $0 == 0 }
        try await db.apply(page([
            .messageUpsert(incoming("a", ts: 1)),
            .messageUpsert(incoming("b", ts: 2)),
            .callUpsert(missedCall("c", start: 3)),
        ]))
        _ = try await firstValue(in: unread) { $0 == 2 }
        _ = try await firstValue(in: missed) { $0 == 1 }
    }

    @Test func callObservation() async throws {
        let stream = db.observeCalls()
        _ = try await firstValue(in: stream) { $0.isEmpty }
        try await db.apply(page([.callUpsert(missedCall("c", start: 3))]))
        let calls = try await firstValue(in: stream) { !$0.isEmpty }
        #expect(calls.map(\.id) == ["c"])
    }

    @Test func cachedGatewayInfoObservation() async throws {
        let status = db.observeGatewayStatus()
        let config = db.observeGatewayConfig()
        _ = try await firstValue(in: status) { $0 == nil }
        _ = try await firstValue(in: config) { $0 == nil }
        try await db.saveModemStatus(ModemStatus(online: false), now: fixedNow)
        try await db.saveGatewayConfig(sampleConfig(maxChars: 70))
        let s = try await firstValue(in: status) { $0 != nil }
        #expect(s?.modem.online == false)
        let c = try await firstValue(in: config) { $0 != nil }
        #expect(c?.limits.smsMaxChars == 70)
    }
}
