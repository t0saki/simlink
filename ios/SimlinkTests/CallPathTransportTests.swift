import Foundation
import SimlinkCalls
import SimlinkCore
import SimlinkMedia
import Testing
@testable import Simlink

/// 记录调用、可以手动发事件的传输层。
@MainActor
final class PathFakeTransport: CallTransport, CallRecordingTap {
    let events: AsyncStream<CallTransportEvent>
    private let continuation: AsyncStream<CallTransportEvent>.Continuation
    private(set) var log: [String] = []
    var recordingSink: (any RecordingSink)?

    init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    func emit(_ event: CallTransportEvent) { continuation.yield(event) }

    func register() async throws {
        log.append("register")
        emit(.registrationChanged(.registered))
    }

    func unregister() async { log.append("unregister") }
    func prepareIncoming(callID: String) async { log.append("prepare \(callID)") }
    func startCall(to number: String, callID: String) async throws { log.append("start \(callID)") }
    func answer(callID: String) async throws { log.append("answer \(callID)") }
    func end(callID: String, reason: TransportHangupReason) async throws { log.append("end \(callID)") }
    func setMuted(_ muted: Bool, callID: String) { log.append("mute \(callID)") }
    func sendDTMF(_ digits: String, callID: String) async throws { log.append("dtmf \(callID)") }
    func audioSessionDidChange(isActive: Bool) { log.append("audio \(isActive)") }
}

@MainActor
final class PathEventLog {
    var events: [CallTransportEvent] = []
}

/// 测试里随时可改的判定结果。
@MainActor
final class PathChoice {
    var path: CallPath
    init(_ path: CallPath) { self.path = path }
}

@MainActor
@Suite("通话路径：通话通道和 mock 假信令的分派")
struct CallPathTransportTests {
    let channel = PathFakeTransport()
    let mock = PathFakeTransport()
    let collected = PathEventLog()
    let transport: CallPathTransport

    init() {
        transport = CallPathTransport(channel: channel, mock: mock)
        let stream = transport.events
        let collected = collected
        Task { for await event in stream { collected.events.append(event) } }
    }

    private static func config(sip: Bool, media: Bool) -> GatewayConfig {
        GatewayConfig(
            sim: .init(),
            sip: sip ? .init(host: "sip.example.com", port: 5061, transport: "tls", domain: "sip.example.com",
                             username: "u", password: "", srtp: "sdes", codecs: ["PCMU"], registerExpires: 120) : nil,
            media: media ? .init() : nil,
            limits: .init(), features: .init())
    }

    @Test("判定规则：密封配对一律走通话通道；明文配对只有带旧 sip 块、没有 media 的（mock）走假信令")
    func resolveRule() {
        #expect(CallPath.resolve(isSealed: true, config: nil) == .callChannel)
        #expect(CallPath.resolve(isSealed: true, config: Self.config(sip: true, media: false)) == .callChannel)
        #expect(CallPath.resolve(isSealed: false, config: nil) == nil)
        #expect(CallPath.resolve(isSealed: false, config: Self.config(sip: true, media: false)) == .mockSignaling)
        #expect(CallPath.resolve(isSealed: false, config: Self.config(sip: false, media: true)) == .callChannel)
        #expect(CallPath.resolve(isSealed: false, config: Self.config(sip: true, media: true)) == .callChannel)
        // media 可以缺省（api.md 2.5）：没有 sip 的就是真实网关。
        #expect(CallPath.resolve(isSealed: false, config: Self.config(sip: false, media: false)) == .callChannel)
    }

    @Test("去电按判定交给对应的实现，之后的操作都跟着这通走；音频会话两边都转")
    func routesOutgoing() async throws {
        transport.resolvePath = { .mockSignaling }
        try await transport.register()
        try await transport.startCall(to: "+8613800138000", callID: "AA")
        try await transport.answer(callID: "aa")
        transport.setMuted(true, callID: "aa")
        try await transport.sendDTMF("1", callID: "aa")
        try await transport.end(callID: "aa", reason: .normal)
        #expect(mock.log == ["register", "start aa", "answer aa", "mute aa", "dtmf aa", "end aa"])
        #expect(channel.log.isEmpty)
        #expect(transport.path(for: "AA") == .mockSignaling)

        transport.audioSessionDidChange(isActive: true)
        #expect(mock.log.last == "audio true")
        #expect(channel.log == ["audio true"])
    }

    @Test("判定变了只影响之后的电话：进行中的那通还归原来的实现")
    func pathChangeKeepsOwner() async throws {
        let choice = PathChoice(.mockSignaling)
        transport.resolvePath = { choice.path }
        await transport.prepareIncoming(callID: "a")
        choice.path = .callChannel
        try await transport.startCall(to: "+8613800138000", callID: "b")
        try await transport.answer(callID: "a")
        try await transport.end(callID: "b", reason: .normal)
        #expect(mock.log == ["prepare a", "answer a"])
        #expect(channel.log == ["start b", "end b"])
    }

    @Test("事件合成一条流；先到的来电事件决定这通的归属；结束后归属清掉")
    func mergesEvents() async throws {
        transport.resolvePath = { .callChannel }
        mock.emit(.incomingInvite(callID: "m"))
        await until { collected.events == [.incomingInvite(callID: "m")] }
        // 来电先收到了 mock 的 invite：prepareIncoming 不再按判定改到通话通道。
        await transport.prepareIncoming(callID: "m")
        try await transport.answer(callID: "m")
        #expect(mock.log == ["prepare m", "answer m"])
        #expect(channel.log.isEmpty)

        mock.emit(.ended(callID: "m", cause: .remoteHangUp))
        await until { collected.events.count == 2 }
        #expect(transport.path(for: "m") == nil, "结束后不再记归属（还没判定过路径）")
    }

    @Test("注册状态只转发当前路径的；切换路径时补发新路径最近的状态")
    func registrationFollowsActivePath() async throws {
        let choice = PathChoice(.callChannel)
        transport.resolvePath = { choice.path }
        try await transport.register()
        await until { collected.events == [.registrationChanged(.registered)] }

        mock.emit(.registrationChanged(.failed("x")))
        await Task.settle()
        channel.emit(.registrationChanged(.failed("通话中断")))
        await until { collected.events.count == 2 }
        #expect(collected.events.last == .registrationChanged(.failed("通话中断")))

        choice.path = .mockSignaling
        try await transport.register()
        await until { collected.events.count == 4 }
        #expect(collected.events.suffix(2) == [.registrationChanged(.failed("x")), .registrationChanged(.registered)])
        #expect(transport.activePath == .mockSignaling)
    }

    @Test("没设判定时走通话通道；录音样本来源是通话通道的")
    func defaults() async throws {
        try await transport.startCall(to: "+8613800138000", callID: "c")
        #expect(channel.log == ["start c"])
        let writer = RecordingWriter()
        transport.recordingSink = writer
        #expect(channel.recordingSink === writer)
        #expect(mock.recordingSink == nil)
        transport.recordingSink = nil
        #expect(channel.recordingSink == nil)
    }

    private func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("等待的条件没有成立", sourceLocation: sourceLocation)
    }
}
