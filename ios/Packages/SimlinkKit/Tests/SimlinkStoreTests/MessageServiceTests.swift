import Foundation
import Testing
@testable import SimlinkStore

@Suite("发送", .timeLimit(.minutes(1)))
struct MessageServiceTests {
    let db: AppDatabase
    let gateway = FakeGateway()
    let ids = Counter()
    let clock = TickingClock()

    init() throws {
        db = try AppDatabase.inMemory()
        // 断言按中文原文写：固定成简体中文，不受跑测试那台机器的语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    func makeService(defaultMaxChars: Int = 1000) -> MessageService {
        MessageService(
            client: gateway, database: db, makeClientID: { [ids] in ids.next("cid-") },
            now: { [clock] in clock.now() }, defaultMaxChars: defaultMaxChars)
    }

    @Test func sendSuccessReplacesLocalRow() async throws {
        let service = makeService()
        let sent = try await service.send(to: mom, body: "  到了吗？\n")

        #expect(sent.id == "m_1")
        #expect(sent.isUnconfirmed == false)
        #expect(sent.body == "到了吗？")
        #expect(await gateway.sendCalls == [.init(peer: mom, body: "到了吗？", clientID: "cid-1")])
        let messages = try await db.messages(peer: mom)
        #expect(messages.map(\.id) == ["m_1"])
        #expect(messages.first?.clientID == "cid-1")
    }

    @Test func localRowIsVisibleBeforeGatewayAnswers() async throws {
        let service = makeService()
        let gate = Latch()
        await gateway.setSendGate(gate)

        let local = try await service.enqueue(to: mom, body: "你好")
        #expect(local.isUnconfirmed)
        #expect(local.status == .queued)
        #expect(try await db.messages(peer: mom).map(\.id) == [local.id])
        #expect(try await db.threads().first?.lastMessage.id == local.id)

        for await _ in gateway.sendEntered { break }
        await gate.open()
        _ = try await firstValue(in: db.observeMessages(peer: mom)) { $0.map(\.id) == ["m_1"] }
    }

    @Test(arguments: [
        (GatewayError.modemOffline, "模块现在不在线"),
        (GatewayError.transport("timed out"), "网络不通，连不上网关"),
        (GatewayError.server(status: 422, code: "bad_number", message: "号码格式不对"), "号码格式不对"),
    ])
    func sendFailureMarksRowFailed(error: GatewayError, reason: String) async throws {
        let service = makeService()
        await gateway.setSendErrors([error])
        let result = try await service.send(to: mom, body: "在吗")
        #expect(result.status == .failed)
        #expect(result.error == reason)
        #expect(result.isUnconfirmed)
        #expect(try await db.messages(peer: mom).map(\.status) == [.failed])
    }

    @Test func retryReusesClientID() async throws {
        let service = makeService()
        await gateway.setSendErrors([.transport("timeout")])
        let failed = try await service.send(to: mom, body: "在吗")
        #expect(failed.status == .failed)

        let retried = try await service.retry(messageID: failed.id)
        #expect(retried.id == "m_1")
        #expect(retried.status == .queued)
        #expect(retried.error == nil)
        let calls = await gateway.sendCalls
        #expect(calls.map(\.clientID) == ["cid-1", "cid-1"])
        #expect(try await db.messages(peer: mom).map(\.id) == ["m_1"])
    }

    @Test func retryOfGatewayRejectedMessageSendsAsNew() async throws {
        let service = makeService()
        try await db.apply(page([.messageUpsert(outgoing("m_old", ts: 5, status: .failed, body: "在吗", clientID: "old"))]))
        let resent = try await service.retry(messageID: "m_old")
        #expect(await gateway.sendCalls.map(\.clientID) == ["cid-1"])
        #expect(resent.id == "m_1")
        #expect(try await db.message(id: "m_old") == nil)
        #expect(await gateway.operationCalls == ["delete:m_old"])
    }

    @Test func retryRejectsSentOrIncomingMessages() async throws {
        let service = makeService()
        try await db.apply(page([
            .messageUpsert(outgoing("ok", ts: 5, status: .sent)),
            .messageUpsert(incoming("in", ts: 6)),
        ]))
        await #expect(throws: MessageService.ComposeError.notRetryable) { try await service.retry(messageID: "ok") }
        await #expect(throws: MessageService.ComposeError.notRetryable) { try await service.retry(messageID: "in") }
        await #expect(throws: MessageService.ComposeError.messageNotFound) { try await service.retry(messageID: "nope") }
    }

    @Test func resumeResubmitsInterruptedSendsWithOriginalClientID() async throws {
        // 上次进程在提交途中被杀（一分钟前）：库里留着一条 queued 的本地行。
        let minuteAgo = clock.now().millisecondsSince1970 - 60_000
        _ = try await db.insertLocalMessage(peer: mom, body: "上次没发完", clientID: "cid-old", now: minuteAgo)
        // 已经确定失败的不自动重发。
        _ = try await db.insertLocalMessage(peer: mom, body: "失败的", clientID: "cid-failed", now: minuteAgo + 1)
        _ = try await db.failLocalMessage(clientID: "cid-failed", reason: "x")

        let service = makeService()
        await service.resumeInterruptedSends()
        #expect(await gateway.sendCalls.map(\.clientID) == ["cid-old"])
        let messages = try await db.messages(peer: mom)
        #expect(messages.filter(\.isUnconfirmed).map(\.clientID) == ["cid-failed"])
        #expect(messages.contains { $0.clientID == "cid-old" && !$0.isUnconfirmed })
    }

    @Test("排队超过网关记住 client_id 的期限（7 天）：不自动续传，标失败并提示可能已发出；期限内的照常续传")
    func resumeSkipsSendsQueuedTooLong() async throws {
        let now = clock.now().millisecondsSince1970
        let window = MessageService.resubmitWindow
        _ = try await db.insertLocalMessage(peer: mom, body: "八天前的", clientID: "cid-stale", now: now - window - 24 * 3600 * 1000)
        _ = try await db.insertLocalMessage(peer: mom, body: "六天前的", clientID: "cid-recent", now: now - window + 24 * 3600 * 1000)

        let service = makeService()
        await service.resumeInterruptedSends()
        #expect(await gateway.sendCalls.map(\.clientID) == ["cid-recent"])
        let stale = try #require(try await db.message(clientID: "cid-stale"))
        #expect(stale.status == .failed)
        #expect(stale.isUnconfirmed)
        #expect(stale.error == "排队太久，可能已经发出；需要的话请重发")

        // 用户看过提示后坚持重发：照常提交（不硬拦）。
        _ = try await service.retry(messageID: stale.id)
        #expect(await gateway.sendCalls.map(\.clientID) == ["cid-recent", "cid-stale"])
    }

    @Test func syncConfirmationBeatsSendResponse() async throws {
        let service = makeService()
        let gate = Latch()
        await gateway.setSendGate(gate)
        let local = try await service.enqueue(to: mom, body: "你好")
        for await _ in gateway.sendEntered { break }

        // 响应还没回来，同步先带来了这条消息的更新状态。
        try await db.apply(page([.messageUpsert(outgoing("m_1", ts: 99, status: .sent, body: "你好", clientID: "cid-1"))]))
        #expect(try await db.message(id: local.id) == nil)

        await gate.open()
        await service.settle()
        // 响应里的旧状态（queued）不能覆盖同步来的新状态。
        let messages = try await db.messages(peer: mom)
        #expect(messages.map(\.id) == ["m_1"])
        #expect(messages.first?.status == .sent)
        #expect(await gateway.sendCalls.count == 1)
    }

    @Test func validationErrorsWriteNothing() async throws {
        try await db.saveGatewayConfig(sampleConfig(maxChars: 5))
        let service = makeService()
        await #expect(throws: MessageService.ComposeError.emptyBody) { try await service.send(to: mom, body: " \n ") }
        await #expect(throws: MessageService.ComposeError.tooLong(length: 6, limit: 5)) {
            try await service.send(to: mom, body: "一二三四五六")
        }
        await #expect(throws: MessageService.ComposeError.recipientNotTextable(.alphanumeric)) {
            try await service.send(to: "Apple", body: "hi")
        }
        await #expect(throws: MessageService.ComposeError.recipientNotTextable(.hidden)) {
            try await service.send(to: "", body: "hi")
        }
        #expect(try await db.threads().isEmpty)
        #expect(await gateway.sendCalls.isEmpty)

        // 上限按 Unicode 标量算：5 个字刚好可以。
        _ = try await service.send(to: bank, body: "一二三四五")
        #expect(await gateway.sendCalls.count == 1)
    }

    /// 看起来像固话只是推测：照样提交，结果以网关为准。
    @Test func landlineLookingNumberIsStillSent() async throws {
        let service = makeService()
        _ = try await service.send(to: "+862158881234", body: "hi")
        #expect(await gateway.sendCalls.count == 1)
    }

    @Test func fallsBackToDefaultLimitWithoutCachedConfig() async throws {
        let service = makeService(defaultMaxChars: 3)
        await #expect(throws: MessageService.ComposeError.tooLong(length: 4, limit: 3)) {
            try await service.send(to: mom, body: "abcd")
        }
    }
}
