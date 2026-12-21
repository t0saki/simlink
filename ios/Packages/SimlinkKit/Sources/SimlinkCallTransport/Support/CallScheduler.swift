import Dispatch
import Foundation

/// 通话通道的计时：单调时钟和定时器。真机用 `DispatchCallScheduler`；测试换成手动拨的，
/// 这样 5 秒探活、15 秒判死、600 ms 断流、10 秒宽限这些都能不等真实时间地测。
public protocol CallScheduler: Sendable {
    /// 单调时钟，纳秒。
    func now() -> UInt64
    /// `delay` 之后在 `queue` 上执行 `work`。返回的令牌可以取消；在 `queue` 上取消之后保证不再执行。
    func schedule(after delay: Duration, on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) -> any CallTimerToken
}

public protocol CallTimerToken: Sendable {
    func cancel()
}

/// 基于 GCD 的实现。
public struct DispatchCallScheduler: CallScheduler {
    public init() {}

    public func now() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    public func schedule(after delay: Duration, on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) -> any CallTimerToken {
        let item = DispatchWorkItem(block: work)
        let nanos = max(0, delay.nanosecondsClamped)
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(nanos)), execute: item)
        return WorkItemToken(item: item)
    }

    private struct WorkItemToken: CallTimerToken, @unchecked Sendable {
        // DispatchWorkItem 的 cancel 本身线程安全。
        let item: DispatchWorkItem
        func cancel() { item.cancel() }
    }
}

extension Duration {
    /// 整数纳秒，超出 Int64 时截到上限（这里的时长都很短，只是防御）。
    var nanosecondsClamped: Int64 {
        let (seconds, attoseconds) = components
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        if overflow { return seconds < 0 ? .min : .max }
        return whole + attoseconds / 1_000_000_000
    }
}
