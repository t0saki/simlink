import Foundation
import SimlinkCore
import SimlinkStore
import Testing
import UserNotifications
@testable import Simlink

@Suite("前台通知展示")
struct ForegroundNotificationTests {
    typealias C = NotificationCoordinator

    @Test("事件流连着：新短信不弹（app 内有横幅），未接来电只进通知中心，其他照常弹")
    func connected() {
        #expect(C.foregroundOptions(for: .sms, eventStreamConnected: true) == [])
        #expect(C.foregroundOptions(for: .missedCall, eventStreamConnected: true) == [.list])
        #expect(C.foregroundOptions(for: .other, eventStreamConnected: true) == [.banner, .list])
    }

    @Test("事件流断着：app 内看不到，系统通知照常弹并更新角标")
    func disconnected() {
        for kind in [RemoteNotificationKind.sms, .missedCall, .other] {
            #expect(C.foregroundOptions(for: kind, eventStreamConnected: false) == [.banner, .list, .sound, .badge])
        }
    }
}

@MainActor
@Suite("角标跟着本地未读数")
struct SessionBadgeTests {
    private let credentials = Credentials(
        baseURL: URL(string: "http://127.0.0.1:9")!, deviceID: "dev_1", token: "t", pushKey: "k")

    private func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<20_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("等待的条件没有成立", sourceLocation: sourceLocation)
    }

    private func page(_ events: [SyncEvent], firstSeq: Int64) -> SyncPage {
        let sequenced = events.enumerated().map { SequencedEvent(seq: firstSeq + Int64($0.offset), event: $0.element) }
        return SyncPage(events: sequenced, next: String(firstSeq + Int64(events.count) - 1), hasMore: false)
    }

    @Test("未读短信 + 没看过的未接来电；两个数都读到才报，不先报 0；变了才报；读完降到 0")
    func badgeFollowsLocalCounts() async throws {
        let database = try AppDatabase.inMemory()
        try await database.apply(page([
            .messageUpsert(Message(
                id: "m1", peer: "95588", direction: .incoming, body: "x", timestamp: 1, status: .received, isRead: false)),
            .callUpsert(CallRecord(
                id: "c1", peer: "95588", direction: .incoming, startTimestamp: 1, endTimestamp: 2,
                result: .missed, isSeen: false)),
        ], firstSeq: 1))

        let session = Session(credentials: credentials, database: database)
        var badges: [Int] = []
        session.onBadgeCountChange = { badges.append($0) }
        await until { badges == [2] }

        try await database.apply(page([.threadRead(peer: "95588", upToTimestamp: 10)], firstSeq: 3))
        await until { badges == [2, 1] }
        #expect(session.badgeCount == 1)
        await session.shutdown()
    }
}
