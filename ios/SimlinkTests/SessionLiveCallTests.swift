import Foundation
import SimlinkCalls
import SimlinkCore
import SimlinkStore
import Testing
@testable import Simlink

@MainActor
@Suite("后台有通话时保持事件流")
struct SessionLiveCallTests {
    @Test("后台、事件流已停时来电进入进行中：自动把事件流连上（INVITE 和对方挂断靠它）")
    func liveCallInBackgroundStartsEventStream() async throws {
        // 端口 9 连不上：只看事件流有没有被启动，不需要真的连上。
        let credentials = Credentials(
            baseURL: URL(string: "http://127.0.0.1:9")!, deviceID: "dev_1", token: "t", pushKey: "k")
        let session = Session(credentials: credentials, database: try AppDatabase.inMemory())
        #expect(session.events.state == .stopped)

        let start = Int64(Date().timeIntervalSince1970 * 1000)
        _ = await session.calls.reportIncoming(
            callID: "c26eaee3-2404-4c2c-be39-a44bc0f511a8", from: "+8613800138000", startTimestamp: start, mustReport: false)
        #expect(session.calls.hasLiveCall)
        for _ in 0..<20_000 where session.events.state == .stopped { await Task.yield() }
        #expect(session.events.state != .stopped)
        await session.shutdown()
    }
}
