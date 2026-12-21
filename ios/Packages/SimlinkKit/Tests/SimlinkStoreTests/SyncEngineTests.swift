import Foundation
import Testing
@testable import SimlinkStore

@Suite("同步引擎", .timeLimit(.minutes(1)))
struct SyncEngineTests {
    let db: AppDatabase
    let gateway = FakeGateway()
    let events = FakeEventSource()

    init() throws {
        db = try AppDatabase.inMemory()
    }

    func makeEngine(pageSize: Int = 200) -> SyncEngine {
        SyncEngine(client: gateway, events: events, database: db, pageSize: pageSize, now: { fixedNow })
    }

    @Test func paginatesUntilHasMoreIsFalse() async throws {
        for i in 1...5 {
            await gateway.emit(.messageUpsert(incoming("m\(i)", ts: Int64(i))))
        }
        let engine = makeEngine(pageSize: 2)
        await engine.syncNow()

        #expect(await gateway.syncCalls == ["0", "2", "4"])
        #expect(try await db.cursor() == "5")
        #expect(try await db.messages(peer: mom).count == 5)
        #expect(engine.state == .idle(lastSuccess: fixedNow))

        // 没有新变更时只请求一次。
        await engine.syncNow()
        #expect(await gateway.syncCalls == ["0", "2", "4", "5"])
    }

    @Test func failedPageKeepsCursorAtLastAppliedPage() async throws {
        for i in 1...4 {
            await gateway.emit(.messageUpsert(incoming("m\(i)", ts: Int64(i))))
        }
        let engine = makeEngine(pageSize: 2)
        // 第一页成功，第二页超时。
        await gateway.setSyncErrors([nil, .transport("timeout")])
        await engine.syncNow()

        #expect(engine.state == .failed(.transport("timeout")))
        #expect(try await db.cursor() == "2")
        #expect(try await db.messages(peer: mom).count == 2)

        // 不会自己重试；下一次触发时从断点继续。
        #expect(await gateway.syncCalls == ["0", "2"])
        await engine.syncNow()
        #expect(try await db.cursor() == "4")
        #expect(engine.state == .idle(lastSuccess: fixedNow))
    }

    @Test func cursorExpiredResetsAndKeepsDrafts() async throws {
        await gateway.emit(.messageUpsert(incoming("old1", ts: 1)))
        await gateway.emit(.messageUpsert(incoming("old2", ts: 2)))
        let engine = makeEngine()
        await engine.syncNow()
        try await db.setDraft("没写完", for: mom)

        // 服务端重启，历史只剩一条新的。
        await gateway.resetServer(with: [.messageUpsert(incoming("new", ts: 3))])
        await gateway.setSyncErrors([.cursorExpired])
        await engine.syncNow()

        #expect(await gateway.syncCalls == ["0", "2", "0"])
        #expect(try await db.messages(peer: mom).map(\.id) == ["new"])
        #expect(try await db.draft(for: mom) == "没写完")
        #expect(try await db.cursor() == "1")
        #expect(engine.state == .idle(lastSuccess: fixedNow))
    }

    @Test func epochCursorsAreOpaqueAndServerResetIsDetected() async throws {
        // 服务端重置后序号又涨过了客户端游标：靠 epoch 识别出来，不会静默漏掉重置后的前几条。
        await gateway.useEpochCursors()
        await gateway.emit(.messageUpsert(incoming("old1", ts: 1)))
        await gateway.emit(.messageUpsert(incoming("old2", ts: 2)))
        let engine = makeEngine()
        await engine.syncNow()
        #expect(try await db.cursor() == "e1:2")

        await gateway.resetServer(with: [
            .messageUpsert(incoming("new1", ts: 3)),
            .messageUpsert(incoming("new2", ts: 4)),
            .messageUpsert(incoming("new3", ts: 5)),
        ])
        await engine.syncNow()

        #expect(await gateway.syncCalls == ["0", "e1:2", "0"])
        #expect(try await db.messages(peer: mom).map(\.id) == ["new1", "new2", "new3"])
        #expect(try await db.cursor() == "e2:3")
        #expect(engine.state == .idle(lastSuccess: fixedNow))
    }

    @Test func cursorExpiredTwiceFails() async throws {
        let engine = makeEngine()
        await gateway.setSyncErrors([.cursorExpired, .cursorExpired])
        await engine.syncNow()
        #expect(engine.state == .failed(.cursorExpired))
    }

    @Test func unauthorizedStopsEngine() async throws {
        let engine = makeEngine()
        await engine.start()
        await gateway.setSyncErrors([.unauthorized])
        await engine.syncNow()
        #expect(engine.state == .unauthorized)

        // 事件订阅被取消。
        for await _ in events.terminated { break }
        // 之后的触发不再请求网关。
        await engine.syncNow()
        #expect(await gateway.syncCalls.count == 1)
    }

    @Test func otherErrorsAreRecordedWithoutRetry() async throws {
        let engine = makeEngine()
        await gateway.setSyncErrors([.server(status: 500, code: "internal", message: "x")])
        await engine.syncNow()
        #expect(engine.state == .failed(.server(status: 500, code: "internal", message: "x")))
        #expect(await gateway.syncCalls.count == 1)
    }

    @Test func singleFlightWithDirtyRerun() async throws {
        await gateway.emit(.messageUpsert(incoming("a", ts: 1)))
        let engine = makeEngine()
        let gate = Latch()
        await gateway.setSyncGate(gate)

        let first = Task { await engine.syncNow() }
        // 等第一轮卡在网关上。
        for await _ in gateway.syncEntered { break }
        #expect(engine.state == .syncing)

        // 同步进行中又来了两次触发：只记脏，不并发。
        let second = Task { await engine.syncNow() }
        let third = Task { await engine.syncNow() }
        await spin { await engine.isDirty }
        await gateway.emit(.messageUpsert(incoming("b", ts: 2)))
        #expect(await gateway.syncCalls == ["0"])

        await gate.open()
        await first.value
        await second.value
        await third.value

        // 第一轮放行后拉到 2，补跑一轮确认没有更多；两次额外触发合并成一轮。
        #expect(await gateway.syncCalls == ["0", "2"])
        #expect(try await db.messages(peer: mom).map(\.id) == ["a", "b"])
        #expect(engine.state == .idle(lastSuccess: fixedNow))
    }

    @Test func stopCancelsInFlightSyncWithoutFailing() async throws {
        await gateway.emit(.messageUpsert(incoming("a", ts: 1)))
        let engine = makeEngine()
        let gate = Latch()
        await gateway.setSyncGate(gate)
        let first = Task { await engine.syncNow() }
        for await _ in gateway.syncEntered { break }

        await engine.stop()
        await gate.open()
        await first.value
        #expect(engine.state == .idle(lastSuccess: nil))

        // 停止后仍可手动同步。
        await engine.syncNow()
        #expect(try await db.message(id: "a") != nil)
        #expect(engine.state == .idle(lastSuccess: fixedNow))
    }

    @Test func eventsDriveSyncAndCachedStatus() async throws {
        let engine = makeEngine()
        let states = engine.stateUpdates()
        await engine.start()
        await gateway.emit(.messageUpsert(incoming("a", ts: 1)))

        events.send(.connected)
        _ = try await firstValue(in: states) { $0 == .idle(lastSuccess: fixedNow) }
        #expect(try await db.message(id: "a") != nil)

        // .connected 顺带刷新状态和配置。
        let status = try await firstValue(in: db.observeGatewayStatus()) { $0 != nil }
        #expect(status?.modem.operatorName == "EXAMPLE")
        _ = try await firstValue(in: db.observeGatewayConfig()) { $0 != nil }

        // .modem 更新缓存状态。
        events.send(.modem(ModemStatus(online: false)))
        _ = try await firstValue(in: db.observeGatewayStatus()) { $0?.modem.online == false }

        // .syncHint 触发增量同步。
        await gateway.emit(.messageUpsert(incoming("b", ts: 2)))
        events.send(.syncHint(seq: 2))
        _ = try await firstValue(in: db.observeMessages(peer: mom)) { $0.count == 2 }
        await engine.stop()
    }

    @Test func stateStreamStartsWithCurrentValue() async throws {
        let engine = makeEngine()
        var iterator = engine.stateUpdates().makeAsyncIterator()
        #expect(await iterator.next() == .idle(lastSuccess: nil))
        await engine.syncNow()
        #expect(await iterator.next() == .syncing)
        #expect(await iterator.next() == .idle(lastSuccess: fixedNow))
    }

    @Test func flushesPendingOperationsBeforePulling() async throws {
        await gateway.emit(.messageUpsert(incoming("a", ts: 7)))
        let engine = makeEngine()
        await engine.syncNow()
        #expect(try await db.markThreadReadLocally(peer: mom, now: 1))

        await engine.syncNow()
        let log = await gateway.log
        #expect(Array(log.suffix(2)) == ["read:\(mom):7", "sync:1"])
        #expect(try await db.pendingOperationCount() == 0)
    }

    @Test func droppedOperationTriggersFullResync() async throws {
        await gateway.emit(.messageUpsert(incoming("a", ts: 7)))
        await gateway.emit(.messageUpsert(incoming("b", peer: bank, ts: 8)))
        let engine = makeEngine()
        await engine.syncNow()

        // 本地删了会话，操作被放弃（响应无法识别；5xx 屡试不成同理）：本地已删的数据要靠从头同步找回来。
        await gateway.setOperationErrors([.decoding("garbage")])
        let service = MessageService(client: gateway, database: db)
        try await service.deleteThread(peer: mom)
        #expect(try await db.messages(peer: mom).isEmpty)
        #expect(try await db.needsFullResync())

        await engine.syncNow()
        #expect(await gateway.syncCalls.last == "0")
        #expect(try await db.messages(peer: mom).map(\.id) == ["a"])
        #expect(try await db.needsFullResync() == false)
    }
}
