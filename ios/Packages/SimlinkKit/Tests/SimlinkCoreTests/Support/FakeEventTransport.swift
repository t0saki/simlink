import Foundation
import Synchronization
import Testing
@testable import SimlinkCore

/// 可编排的假事件流连接：每次 `open()` 按脚本连上或失败，测试再往最新的连接里写字节或关掉它。
final class FakeEventTransport: EventStreamTransport {
    enum Step: Sendable {
        case connect
        case fail(any Error)
    }

    private struct State {
        var script: [Step]
        var connections: [AsyncThrowingStream<Data, any Error>.Continuation] = []
        var openCount = 0
        var terminated = 0
    }

    private let state: Mutex<State>

    /// 脚本用完后默认都能连上。
    init(_ script: [Step] = []) {
        state = Mutex(State(script: script))
    }

    func open() async throws -> AsyncThrowingStream<Data, any Error> {
        let step = state.withLock { s -> Step in
            s.openCount += 1
            return s.script.isEmpty ? .connect : s.script.removeFirst()
        }
        if case .fail(let e) = step { throw e }
        let (stream, c) = AsyncThrowingStream.makeStream(of: Data.self)
        c.onTermination = { [weak self] _ in
            self?.state.withLock { $0.terminated += 1 }
        }
        state.withLock { $0.connections.append(c) }
        return stream
    }

    var openCount: Int { state.withLock { $0.openCount } }
    var terminatedCount: Int { state.withLock { $0.terminated } }

    func send(_ text: String) {
        let c = state.withLock { $0.connections.last }
        c?.yield(Data(text.utf8))
    }

    /// 关掉最新的连接（服务端关闭或网络错误）。
    func close(throwing error: (any Error)? = nil) {
        let c = state.withLock { $0.connections.last }
        c?.finish(throwing: error)
    }

    func waitForOpenCount(_ n: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        let limit = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < limit {
            if openCount >= n { return }
            await Task.yield()
        }
        Issue.record("open() 次数到不了 \(n)，当前 \(openCount)", sourceLocation: sourceLocation)
    }

    func waitForTerminated(_ n: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        let limit = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < limit {
            if terminatedCount >= n { return }
            await Task.yield()
        }
        Issue.record("连接终止次数到不了 \(n)，当前 \(terminatedCount)", sourceLocation: sourceLocation)
    }
}

/// 从 AsyncStream 里按顺序取下一个元素。死等由 suite 的 timeLimit 兜底。
struct Next<Element: Sendable> {
    var iterator: AsyncStream<Element>.Iterator

    init(_ stream: AsyncStream<Element>) {
        iterator = stream.makeAsyncIterator()
    }

    mutating func callAsFunction() async -> Element? {
        await iterator.next()
    }
}
