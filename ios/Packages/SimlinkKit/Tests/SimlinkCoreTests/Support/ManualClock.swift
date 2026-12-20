import Foundation
import Synchronization
import Testing

/// 手动推进的时钟：`sleep` 挂起直到测试调用 `advance(by:)` 越过它的截止时刻。
final class ManualClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private struct Sleeper {
        var deadline: Instant
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Instant(offset: .zero)
        var sleepers: [UInt64: Sleeper] = [:]
        var nextID: UInt64 = 0
    }

    private let state = Mutex(State())

    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = state.withLock { s -> UInt64 in
            s.nextID += 1
            return s.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                state.withLock { s in
                    if Task.isCancelled {
                        c.resume(throwing: CancellationError())
                    } else if deadline <= s.now {
                        c.resume()
                    } else {
                        s.sleepers[id] = Sleeper(deadline: deadline, continuation: c)
                    }
                }
            }
        } onCancel: {
            let c = state.withLock { $0.sleepers.removeValue(forKey: id)?.continuation }
            c?.resume(throwing: CancellationError())
        }
    }

    /// 推进时间，唤醒到期的 sleeper。
    func advance(by d: Duration) {
        let due = state.withLock { s -> [CheckedContinuation<Void, any Error>] in
            s.now = s.now.advanced(by: d)
            let now = s.now
            let ids = s.sleepers.filter { $0.value.deadline <= now }.map(\.key)
            return ids.compactMap { s.sleepers.removeValue(forKey: $0)?.continuation }
        }
        for c in due { c.resume() }
    }

    /// 当前挂起的 sleeper 的截止时刻（相对起点）。
    var deadlines: [Duration] {
        state.withLock { $0.sleepers.values.map(\.deadline.offset).sorted() }
    }

    /// 等到有 sleeper 的截止时刻满足条件。靠让出调度轮询，不真等时间；5 秒兜底防死等。
    func waitForSleeper(
        sourceLocation: SourceLocation = #_sourceLocation,
        _ predicate: (Duration) -> Bool
    ) async {
        let limit = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < limit {
            if deadlines.contains(where: predicate) { return }
            await Task.yield()
        }
        Issue.record("等不到满足条件的 sleeper，当前：\(deadlines)", sourceLocation: sourceLocation)
    }

    func waitForSleeper(at deadline: Duration, sourceLocation: SourceLocation = #_sourceLocation) async {
        await waitForSleeper(sourceLocation: sourceLocation) { $0 == deadline }
    }
}
