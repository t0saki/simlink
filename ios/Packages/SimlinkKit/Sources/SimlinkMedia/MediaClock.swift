import Darwin
import Synchronization

/// 单调时钟，纳秒。抖动缓冲记到达时刻、上行泵排 20 ms 的节奏都用它；测试换成手动拨的。
public protocol MediaClock: Sendable {
    func now() -> UInt64
}

/// 系统的单调时钟（开机以来、不含睡眠，和 `DispatchTime` 同源）。通话期间设备不会睡眠。
public struct SystemMediaClock: MediaClock {
    public init() {}

    public func now() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }
}

/// 手动拨动的时钟：测试和离线模拟用。
public final class ManualMediaClock: MediaClock {
    private let nanos: Atomic<UInt64>

    public init(nanoseconds: UInt64 = 1_000_000_000) {
        nanos = Atomic(nanoseconds)
    }

    public func now() -> UInt64 {
        nanos.load(ordering: .acquiring)
    }

    public func set(_ nanoseconds: UInt64) {
        nanos.store(nanoseconds, ordering: .releasing)
    }

    public func advance(by duration: Duration) {
        nanos.add(UInt64(max(0, duration.nanoseconds)), ordering: .acquiringAndReleasing)
    }
}
