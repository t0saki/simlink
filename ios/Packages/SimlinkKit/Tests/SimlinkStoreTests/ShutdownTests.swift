import Foundation
import Testing
@testable import SimlinkStore

/// 解除配对的顺序是"停掉全部任务 → 清库"：停完之后迟到的网络响应不能再把数据写回库里。
@Suite("解除配对时的收尾", .timeLimit(.minutes(1)))
struct ShutdownTests {
    let db: AppDatabase
    let gateway = FakeGateway()
    let events = FakeEventSource()

    init() throws {
        db = try AppDatabase.inMemory()
    }

    @Test func cancelAllWaitsForInFlightSendBeforeWipe() async throws {
        let service = MessageService(client: gateway, database: db)
        let gate = Latch()
        await gateway.setSendGate(gate)
        _ = try await service.enqueue(to: mom, body: "马上到")
        for await _ in gateway.sendEntered { break }

        // 响应在取消之后才回来（高延迟的链路）。
        let closing = Task { await service.cancelAll() }
        await gate.open()
        await closing.value
        try await db.wipe()

        await service.settle()
        #expect(try await db.messages(peer: mom).isEmpty)
    }

    @Test func writesAfterCancelAllAreRejected() async throws {
        let service = MessageService(client: gateway, database: db)
        await service.cancelAll()

        await #expect(throws: CancellationError.self) { try await service.enqueue(to: mom, body: "你好") }
        await #expect(throws: CancellationError.self) { try await service.markThreadRead(peer: mom) }
        await #expect(throws: CancellationError.self) { try await service.deleteThread(peer: mom) }
        #expect(try await db.messages(peer: mom).isEmpty)
        #expect(await gateway.sendCalls.isEmpty)
    }

    @Test func syncShutdownWaitsForRunningPageBeforeWipe() async throws {
        await gateway.emit(.messageUpsert(incoming("m1", ts: 1)))
        let engine = SyncEngine(client: gateway, events: events, database: db)
        let gate = Latch()
        await gateway.setSyncGate(gate)

        let syncing = Task { await engine.syncNow() }
        await spin { await gateway.syncCalls.count == 1 }
        let closing = Task { await engine.shutdown() }
        await gate.open()
        await closing.value
        try await db.wipe()

        await syncing.value
        #expect(try await db.messages(peer: mom).isEmpty)

        // 之后的触发都不再联网、不再写库。
        await engine.syncNow()
        await engine.start()
        #expect(await gateway.syncCalls.count == 1)
        #expect(try await db.messages(peer: mom).isEmpty)
    }
}
