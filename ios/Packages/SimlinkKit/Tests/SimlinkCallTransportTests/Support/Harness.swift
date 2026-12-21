import CryptoKit
import Foundation
import Testing
@testable import SimlinkCallTransport
@testable import SimlinkCore
import SimlinkCalls
import SimlinkMedia

/// 一套接好假 socket、手动计时器和回环引擎的 `GatewayCallTransport`。
@MainActor
final class ChannelHarness {
    nonisolated static let number = "+8613800138000"
    nonisolated static let incomingID = "6f1c2a9e-0d4b-4c55-9a51-3e8b1f2d7c10"
    nonisolated static let outgoingID = "0b7d3e5a-91c2-4f6e-8a1d-5c4b3a2f1e09"

    let scheduler = ManualScheduler()
    let factory = FakeSocketFactory()
    let mediaClock = ManualMediaClock()
    let engine: LoopbackVoiceEngine
    let homeKey: Curve25519.KeyAgreement.PrivateKey?
    let credentials: Credentials
    let fallback = FakeFallbackClient()
    let transport: GatewayCallTransport
    let timing: CallChannelTiming
    private(set) var events: [CallTransportEvent] = []
    private var collector: Task<Void, Never>?

    /// - Parameter collectEvents: 为 false 时不消费 `transport.events`（交给 `CallManager`：事件流只能有一个消费者）。
    init(
        sealed: Bool = true, microphone: LoopbackVoiceEngine.Microphone = .silence,
        timing: CallChannelTiming = .init(), collectEvents: Bool = true
    ) {
        let engine = LoopbackVoiceEngine(microphone: microphone, clock: mediaClock, runsTimer: false)
        self.engine = engine
        self.timing = timing
        if sealed {
            let home = Curve25519.KeyAgreement.PrivateKey()
            homeKey = home
            credentials = Credentials(
                baseURL: URL(string: "https://relay.example.com/a/phone-secret")!,
                deviceID: "d_test", token: "tok-test", pushKey: "a2V5",
                homePublicKey: home.publicKey.rawRepresentation,
                devicePrivateKey: SealedKeys.generateDevicePrivateKey()
            )
        } else {
            homeKey = nil
            credentials = Credentials(
                baseURL: URL(string: "http://gateway.example.com:8080")!,
                deviceID: "d_test", token: "tok-test", pushKey: "a2V5"
            )
        }
        transport = GatewayCallTransport(
            credentials: credentials, fallback: fallback,
            configuration: .init(
                timing: timing, socketFactory: factory, scheduler: scheduler, makeEngine: { engine }
            )
        )
        guard collectEvents else { return }
        let stream = transport.events
        collector = Task { [weak self] in
            for await event in stream {
                self?.events.append(event)
            }
        }
    }

    // MARK: - 通道

    /// 第 `index` 条连接（从 0 起）对面的 home。
    func home(_ index: Int, sourceLocation: SourceLocation = #_sourceLocation) async -> FakeHomePeer {
        await waitUntil("第 \(index + 1) 条连接", sourceLocation: sourceLocation) { self.factory.sockets.count > index }
        return FakeHomePeer(socket: factory.sockets[index], homeKey: homeKey)
    }

    func link(_ callID: String) -> CallLink? { transport.link(for: callID) }

    /// 等通道队列和引擎队列上排着的事做完。
    func drain(_ callID: String) {
        link(callID)?.drain()
    }

    /// 推进通道的计时器。
    func advance(by duration: Duration) {
        scheduler.advance(by: duration)
    }

    // MARK: - 事件

    func waitForEvent(
        _ description: String = "", sourceLocation: SourceLocation = #_sourceLocation,
        _ predicate: @escaping (CallTransportEvent) -> Bool
    ) async {
        await waitUntil(description, sourceLocation: sourceLocation) { self.events.contains(where: predicate) }
    }

    func waitForEvent(_ event: CallTransportEvent, sourceLocation: SourceLocation = #_sourceLocation) async {
        await waitForEvent("\(event)", sourceLocation: sourceLocation) { $0 == event }
    }

    /// 除注册状态之外的事件。
    var callEvents: [CallTransportEvent] {
        events.filter { if case .registrationChanged = $0 { false } else { true } }
    }

    /// 让主 actor 上排着的事件处理完，再断言"没有发生"。
    func settle() async {
        for _ in 0..<50 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    // MARK: - 场景

    /// 来电：prepareIncoming → home 握手 → 收到 attach → 回 ringing。返回那条连接的 home。
    func ringingIncoming(_ callID: String = ChannelHarness.incomingID) async throws -> FakeHomePeer {
        await transport.prepareIncoming(callID: callID)
        let home = await home(0)
        try await home.accept()
        home.state("ringing", callID: callID)
        await waitForEvent(.incomingInvite(callID: callID))
        return home
    }

    /// 去电：startCall → home 握手 → 收到 dial（startCall 返回）。
    func dialing(_ callID: String = ChannelHarness.outgoingID) async throws -> FakeHomePeer {
        let transport = self.transport
        let start = Pending { try await transport.startCall(to: ChannelHarness.number, callID: callID) }
        let home = await home(0)
        try await home.accept()
        try await start.value()
        return home
    }

    /// 推进回环引擎的"声卡"：每 20 ms 一拍，共 `frames` 拍。
    func tickEngine(frames: Int, callID: String) {
        for _ in 0..<frames {
            mediaClock.advance(by: .milliseconds(20))
            engine.tick()
        }
        drain(callID)
    }
}
