import Foundation
import SimlinkCalls
import SimlinkCore
import SimlinkStore
import Testing
import UserNotifications
@testable import Simlink

nonisolated private let callID = "dc8ea890-9f25-46c2-bb8c-ee4b9e75f833"

// MARK: - response → 动作

@Suite("通知操作的解析")
struct NotificationResponseActionTests {
    typealias Action = NotificationResponseAction

    func parse(
        _ identifier: String, text: String? = nil, userInfo: [AnyHashable: Any],
        title: String = "妈妈", thread: String = "5f0c9e1b7a2d4c3e"
    ) -> Action {
        Action(actionIdentifier: identifier, userText: text, userInfo: userInfo, title: title, threadIdentifier: thread)
    }

    let sms: [AnyHashable: Any] = ["type": "sms", "id": "m_1", "peer": "+8613800138000"]
    let codeSMS: [AnyHashable: Any] = [
        "type": "sms", "id": "m_1", "peer": "95588", "code": "482913", "code_kind": "verification",
    ]
    let missed: [AnyHashable: Any] = ["type": "call_missed", "call_id": callID, "peer": "+862158881234"]

    @Test("点通知本体：和以前一样打开会话 / 通话详情，没有 peer 时只切 tab")
    func defaultAction() {
        let open = UNNotificationDefaultActionIdentifier
        #expect(parse(open, userInfo: sms) == .open(.thread("+8613800138000")))
        #expect(parse(open, userInfo: missed) == .open(.call(id: callID)))
        #expect(parse(open, userInfo: ["type": "sms"]) == .open(.tab(.sms)))
    }

    @Test("回复：去掉首尾空白，带上原通知的标题和分组")
    func reply() {
        let action = parse(NotificationActionID.reply.rawValue, text: "  好的，马上到\n", userInfo: sms)
        #expect(action == .reply(ReplyRequest(
            peer: "+8613800138000", text: "好的，马上到", title: "妈妈", threadIdentifier: "5f0c9e1b7a2d4c3e")))
    }

    @Test("回复：内容是空的、只有空白、没有 peer，都不做什么")
    func emptyReply() {
        let reply = NotificationActionID.reply.rawValue
        #expect(parse(reply, text: nil, userInfo: sms) == .none)
        #expect(parse(reply, text: "", userInfo: sms) == .none)
        #expect(parse(reply, text: " \n\t ", userInfo: sms) == .none)
        #expect(parse(reply, text: "好的", userInfo: ["type": "sms"]) == .none)
    }

    @Test("复制验证码：码和种类来自 userInfo；认不出种类按验证码；没有码不做什么")
    func copyCode() {
        let copy = NotificationActionID.copyCode.rawValue
        #expect(parse(copy, userInfo: codeSMS) == .copyCode("482913", kind: .verification))
        var pickup = codeSMS
        pickup["code"] = "3-2-1047"
        pickup["code_kind"] = "pickup"
        #expect(parse(copy, userInfo: pickup) == .copyCode("3-2-1047", kind: .pickup))
        var noKind = codeSMS
        noKind["code_kind"] = nil
        #expect(parse(copy, userInfo: noKind) == .copyCode("482913", kind: .verification))
        #expect(parse(copy, userInfo: sms) == .none)
        #expect(parse(copy, userInfo: ["type": "sms", "code": ""]) == .none)
    }

    @Test("回拨：有号码就回拨；拿不到号码时像点通知本体一样进通话详情（app 反正已经打开了）")
    func callBack() {
        let call = NotificationActionID.callBack.rawValue
        #expect(parse(call, userInfo: missed) == .callBack("+862158881234"))
        var hidden = missed
        hidden["peer"] = ""
        #expect(parse(call, userInfo: hidden) == .open(.call(id: callID)))
        var noPeer = missed
        noPeer["peer"] = nil
        #expect(parse(call, userInfo: noPeer) == .open(.call(id: callID)))
    }

    @Test("划掉通知、不认识的操作：不做什么")
    func otherActions() {
        #expect(parse(UNNotificationDismissActionIdentifier, userInfo: sms) == .none)
        #expect(parse("simlink.unknown", text: "好的", userInfo: sms) == .none)
    }
}

// MARK: - 登记的类别

@Suite("通知类别的登记")
struct NotificationCategoryRegistrationTests {
    init() {
        AppLanguage.pin(.simplifiedChinese)
    }

    func category(_ c: NotificationCategory, in language: AppLanguage = .simplifiedChinese) throws -> UNNotificationCategory {
        try #require(NotificationCategory.registrations(in: language).first { $0.identifier == c.rawValue })
    }

    @Test("四个类别，标识和扩展写进通知的一致，按钮顺序同 SimlinkCore")
    func identifiers() throws {
        let all = NotificationCategory.registrations(in: .simplifiedChinese)
        #expect(Set(all.map(\.identifier)) == Set(NotificationCategory.allCases.map(\.rawValue)))
        for c in NotificationCategory.allCases {
            #expect(try category(c).actions.map(\.identifier) == c.actions.map(\.rawValue))
        }
    }

    @Test("回复是文字输入：不打开 app、不要求解锁；输入框的占位字和发送按钮")
    func replyAction() throws {
        let action = try #require(try category(.reply).actions.first as? UNTextInputNotificationAction)
        #expect(action.title == "回复")
        #expect(action.textInputPlaceholder == "短信")
        #expect(action.textInputButtonTitle == "发送")
        #expect(!action.options.contains(.foreground))
        #expect(!action.options.contains(.authenticationRequired))
    }

    @Test("复制验证码不打开 app、不要求解锁；回拨打开 app")
    func otherActions() throws {
        let copy = try #require(try category(.copyCodeAndReply).actions.first)
        #expect(copy.title == "复制验证码")
        #expect(!(copy is UNTextInputNotificationAction))
        #expect(!copy.options.contains(.foreground))
        #expect(!copy.options.contains(.authenticationRequired))

        let call = try #require(try category(.callBack).actions.first)
        #expect(call.title == "回拨")
        #expect(call.options.contains(.foreground))
    }

    @Test("英文的按钮")
    func english() throws {
        let reply = try #require(try category(.reply, in: .english).actions.first as? UNTextInputNotificationAction)
        #expect(reply.title == "Reply")
        #expect(reply.textInputPlaceholder == "Text Message")
        #expect(reply.textInputButtonTitle == "Send")
        #expect(try category(.copyCode, in: .english).actions.map(\.title) == ["Copy Code"])
        #expect(try category(.callBack, in: .english).actions.map(\.title) == ["Call Back"])
    }

    @Test("回复没发出去的本地通知：前台时也照常弹，不管事件流连没连着")
    func replyFailureShownInForeground() {
        for connected in [true, false] {
            #expect(NotificationCoordinator.foregroundOptions(
                for: .sms, eventStreamConnected: connected, isReplyFailure: true) == [.banner, .list, .sound])
        }
        #expect(LocalNotification.isReplyFailure(["type": "sms", "peer": "1", "reply_failed": "1"]))
        #expect(!LocalNotification.isReplyFailure(["type": "sms", "peer": "1"]))
    }
}

// MARK: - 回复的各条路径

@MainActor
private final class FakeSender: ReplySending {
    var result: ReplyResult?
    private(set) var calls: [(text: String, peer: PeerID, timeLimit: Duration)] = []

    init(_ result: ReplyResult?) {
        self.result = result
    }

    func sendReply(_ text: String, to peer: PeerID, timeLimit: Duration) async -> ReplyResult? {
        calls.append((text, peer, timeLimit))
        return result
    }
}

@MainActor
private final class FakePoster: LocalNotificationPosting {
    private(set) var posted: [LocalNotification] = []

    func post(_ notification: LocalNotification) async {
        posted.append(notification)
    }
}

@MainActor
@Suite("通知上的回复")
struct NotificationReplierTests {
    init() {
        AppLanguage.pin(.simplifiedChinese)
    }

    let request = ReplyRequest(
        peer: "+8613800138000", text: "好的，马上到", title: "妈妈", threadIdentifier: "5f0c9e1b7a2d4c3e")

    func failure(_ body: String) -> LocalNotification {
        LocalNotification(
            title: "妈妈", body: body, threadIdentifier: "5f0c9e1b7a2d4c3e",
            userInfo: ["type": "sms", "peer": "+8613800138000", "reply_failed": "1"])
    }

    @Test("发出去了：不发本地通知；上限不超过 25 秒")
    func sent() async {
        let sender = FakeSender(.sent)
        let poster = FakePoster()
        let replier = NotificationReplier(target: { .session(sender) }, poster: poster)
        #expect(await replier.reply(request) == .sent)
        #expect(sender.calls.count == 1)
        #expect(sender.calls.first?.text == "好的，马上到")
        #expect(sender.calls.first?.peer == "+8613800138000")
        #expect(sender.calls.first?.timeLimit == NotificationReplier.defaultTimeLimit)
        #expect(NotificationReplier.defaultTimeLimit <= .seconds(25))
        #expect(poster.posted.isEmpty)
    }

    @Test("网关没收下：本地通知标题沿用原通知，正文带原因，点开进那个会话")
    func failed() async {
        let poster = FakePoster()
        let replier = NotificationReplier(
            target: { .session(FakeSender(.failed(reason: "家里的模块不在线"))) }, poster: poster)
        #expect(await replier.reply(request) == .failed(reason: "家里的模块不在线"))
        #expect(poster.posted == [failure("回复没有发出去：家里的模块不在线")])
        #expect(NotificationDestination(userInfo: poster.posted[0].userInfo) == .thread("+8613800138000"))
    }

    @Test("超时：按失败处理，但不说一定没发出（库里那条下次打开会接着提交）")
    func timedOut() async {
        let poster = FakePoster()
        let replier = NotificationReplier(target: { .session(FakeSender(nil)) }, poster: poster)
        let reason = "网关迟迟没有回应，请打开会话查看是否已发出"
        #expect(await replier.reply(request) == .failed(reason: reason))
        #expect(poster.posted == [failure("回复没有发出去：\(reason)")])
    }

    @Test("未配对、凭据读不出：不碰会话，按失败处理")
    func notPairedOrUnavailable() async {
        for (target, reason) in [
            (NotificationReplier.Target.notPaired, "Simlink 还没有和网关配对"),
            (.unavailable, "暂时读不到配对信息，请解锁 iPhone 后再试"),
        ] {
            let poster = FakePoster()
            let replier = NotificationReplier(target: { target }, poster: poster)
            #expect(await replier.reply(request) == .failed(reason: reason))
            #expect(poster.posted == [failure("回复没有发出去：\(reason)")])
        }
    }

    @Test("原通知没有标题时用格式化后的号码")
    func titleFallback() {
        var untitled = request
        untitled.title = ""
        let n = NotificationReplier.failureNotification(for: untitled, result: .failed(reason: "x"))
        #expect(n.title == "138 0013 8000")
    }

    @Test("英文的失败通知和原因")
    func english() {
        let n = NotificationReplier.failureNotification(
            for: request, result: .failed(reason: ReplyText.timedOut(in: .english)), in: .english)
        #expect(n.body == "Reply not sent: The gateway didn’t respond in time. Open the conversation to see whether it was sent.")
        #expect(ReplyText.notPaired(in: .english) == "Simlink isn’t paired with a gateway")
        #expect(ReplyText.unavailable(in: .english) == "Pairing info isn’t available yet. Unlock your iPhone and try again.")
        #expect(ReplyText.tooLongSavedAsDraft(in: .english) == "The message is too long, so it was saved as a draft")
    }
}

// MARK: - Session 的后台入口

/// 记录数据库挂起 / 恢复。`AppDatabase.suspendAll()` / `resumeAll()` 发的是 GRDB 的这两个通知（全进程广播）。
nonisolated private final class SuspensionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var tokens: [any NSObjectProtocol] = []

    init() {
        for (name, label) in [("GRDB.Database.Suspend", "suspend"), ("GRDB.Database.Resume", "resume")] {
            tokens.append(NotificationCenter.default.addObserver(
                forName: Notification.Name(name), object: nil, queue: nil
            ) { [weak self] _ in
                self?.lock.withLock { self?.recorded.append(label) }
            })
        }
    }

    deinit {
        for token in tokens { NotificationCenter.default.removeObserver(token) }
    }

    var events: [String] { lock.withLock { recorded } }
}

@MainActor
private final class Gate {
    var isOpen = false
}

/// 挂起、恢复是全进程广播：这一组串行跑，别的测试套件不会挂起数据库。
@MainActor
@Suite("后台做事的入口", .serialized)
struct SessionBackgroundWorkTests {
    init() {
        AppLanguage.pin(.simplifiedChinese)
    }

    private func makeSession(database: AppDatabase? = nil) throws -> Session {
        // 端口 9 连不上：发送走真实的失败路径，不需要 mock。
        let credentials = Credentials(
            baseURL: URL(string: "http://127.0.0.1:9")!, deviceID: "dev_1", token: "t", pushKey: "k")
        return Session(
            credentials: credentials, database: try database ?? AppDatabase.inMemory(),
            audio: .inert(recordingsDirectory: TestDirectory.make()))
    }

    private func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("等待的条件没有成立", sourceLocation: sourceLocation)
    }

    /// 给收尾的异步部分留时间，确认它确实没挂起。
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(300))
    }

    @Test("后台、没有通话：先恢复数据库再做，做完照进后台的做法挂起")
    func backgroundWithoutCall() async throws {
        let session = try makeSession()
        let probe = SuspensionProbe()
        let during = await session.performInBackground(timeLimit: .seconds(5)) { _ in probe.events }
        #expect(during == ["resume"])
        await until { probe.events == ["resume", "suspend"] }
        #expect(session.events.state == .stopped, "发短信走 HTTPS，不连事件流")
        await session.shutdown()
    }

    @Test("前台：直接做，不恢复也不挂起")
    func foreground() async throws {
        let session = try makeSession()
        session.enterForeground()
        let probe = SuspensionProbe()
        let result = await session.performInBackground(timeLimit: .seconds(5)) { _ in 42 }
        #expect(result == 42)
        await settle()
        #expect(probe.events == [])
        await session.shutdown()
    }

    @Test("后台、有通话：做完不挂起（通话还要用库和事件流）")
    func backgroundWithCall() async throws {
        let session = try makeSession()
        _ = await session.calls.reportIncoming(
            callID: "c26eaee3-2404-4c2c-be39-a44bc0f511a8", from: "+8613800138000",
            startTimestamp: Int64(Date().timeIntervalSince1970 * 1000), mustReport: false)
        #expect(session.calls.hasLiveCall)
        // 有通话时会话自己先把事件流连上（prepareForIncomingCall），等它做完再开始观察。
        await until { session.events.state != .stopped }
        let probe = SuspensionProbe()
        let result = await session.performInBackground(timeLimit: .seconds(5)) { _ in 1 }
        #expect(result == 1)
        await settle()
        #expect(session.calls.hasLiveCall)
        #expect(!probe.events.contains("suspend"))
        await session.shutdown()
    }

    @Test("超时：不再等，返回 nil，照样收尾挂起")
    func timeLimit() async throws {
        let session = try makeSession()
        let probe = SuspensionProbe()
        let start = ContinuousClock.now
        let result: Int? = await session.performInBackground(timeLimit: .milliseconds(100)) { _ in
            try? await Task.sleep(for: .seconds(3))
            return 1
        }
        #expect(result == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
        await until { probe.events == ["resume", "suspend"] }
        await session.shutdown()
    }

    @Test("两件事重叠：先做完的那件不挂起，最后一件做完才挂")
    func overlapping() async throws {
        let session = try makeSession()
        let probe = SuspensionProbe()
        let gate = Gate()
        let slow = Task {
            await session.performInBackground(timeLimit: .seconds(5)) { _ in
                while !gate.isOpen { try? await Task.sleep(for: .milliseconds(10)) }
                return 1
            }
        }
        await until { probe.events == ["resume"] }
        #expect(await session.performInBackground(timeLimit: .seconds(5)) { _ in 2 } == 2)
        await settle()
        #expect(!probe.events.contains("suspend"))
        gate.isOpen = true
        #expect(await slow.value == 1)
        await until { probe.events.last == "suspend" }
        await session.shutdown()
    }

    @Test("回复发不出去：库里留下一条失败的消息（会话里能重试），原因是发送失败的那套说法")
    func replyFailureKeepsMessage() async throws {
        let session = try makeSession()
        let result = await session.sendReply("好的，马上到", to: "+8613800138000", timeLimit: .seconds(20))
        #expect(result == .failed(reason: "网络不通，连不上网关"))
        let messages = try await session.database.messages(peer: "+8613800138000")
        #expect(messages.count == 1)
        #expect(messages.first?.body == "好的，马上到")
        #expect(messages.first?.status == .failed)
        #expect(messages.first?.error == "网络不通，连不上网关")
        await session.shutdown()
    }

    @Test("回复太长：库里没有消息，文字接在已有草稿后面")
    func tooLongReplyKeptAsDraft() async throws {
        let database = try AppDatabase.inMemory()
        try await database.setDraft("先写了一半", for: "+8613800138000")
        let session = try makeSession(database: database)
        let text = String(repeating: "字", count: 1001)
        let result = await session.sendReply(text, to: "+8613800138000", timeLimit: .seconds(5))
        #expect(result == .failed(reason: "信息太长，已存为草稿"))
        #expect(try await database.messages(peer: "+8613800138000").isEmpty)
        #expect(try await database.draft(for: "+8613800138000") == "先写了一半\n" + text)
        #expect(session.drafts.text(for: "+8613800138000") == "先写了一半\n" + text, "输入框里看到的和库里一致")
        await session.shutdown()
    }
}
