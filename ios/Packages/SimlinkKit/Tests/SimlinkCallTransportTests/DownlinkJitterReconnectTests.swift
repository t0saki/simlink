import Foundation
import Testing
@testable import SimlinkCallTransport
@testable import SimlinkCore
import SimlinkCalls
import SimlinkMedia

/// 断线接回之后的下行抖动估计：新连接的到达时刻和旧连接不可比，不能把断线时长当成到达抖动。
@MainActor
@Suite("断线接回后的下行抖动")
struct DownlinkJitterReconnectTests {
    init() {
        AppLanguage.pin(.simplifiedChinese)
    }

    typealias H = ChannelHarness

    @Test("通话中断线 2 秒后接回：抖动缓冲的目标水位几帧内回到 40 ms，不被钉在 200 ms")
    func targetRecoversAfterReconnect() async throws {
        let h = ChannelHarness()
        let id = H.incomingID
        let home = try await h.ringingIncoming(id)
        try await h.transport.answer(callID: id)
        home.state("active", callID: id)
        h.transport.audioSessionDidChange(isActive: true)
        h.drain(id)

        // 旧连接上匀速到达 300 帧（6 秒）。
        for seq in 0..<300 {
            home.sendAudio(seq: UInt32(seq))
            h.drain(id)
            h.tickEngine(frames: 1, callID: id)
        }
        #expect(h.engine.stats.playout.targetDelay == .milliseconds(40))

        home.socket.drop()
        h.advance(by: .zero)
        let home2 = await h.home(1)
        try await home2.accept()
        home2.state("active", callID: id)
        // 断了 2 秒才接回。
        h.mediaClock.advance(by: .seconds(2))
        h.engine.tick()

        // 新连接上 home 的 seq 从 0 重新计，匀速到达。
        for seq in 0..<10 {
            home2.sendAudio(seq: UInt32(seq))
            h.drain(id)
            h.tickEngine(frames: 1, callID: id)
        }
        let stats = h.engine.stats.playout
        #expect(stats.targetDelay <= .milliseconds(60), "接回后目标水位 \(stats.targetDelay)")
        #expect(stats.receivedFrames == 310)
        #expect(stats.lostFrames == 0)
    }
}
