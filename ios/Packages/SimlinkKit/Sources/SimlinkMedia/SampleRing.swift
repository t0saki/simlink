import Synchronization

/// 单生产者、单消费者（SPSC）的 Int16 环形缓冲，给实时音频线程和普通线程之间传样本用。
///
/// 不变式（`@unchecked Sendable` 的依据）：
/// - 同一时刻最多一个线程调用生产者方法（`write`），最多一个线程调用消费者方法（`read`、`discard`、`discardAll`）。
///   两个角色可以换线程，但换手前后要有先后关系（比如前一个线程的音频单元已经停掉并销毁、泵队列已经 `sync` 过）。
/// - `writeCount` 只由生产者改，`readCount` 只由消费者改；两者都是单调递增的累计样本数，差值就是可读样本数，
///   永远在 `0...capacity` 之间。64 位累计值按 8 kHz 要几千万年才溢出，不处理回绕。
/// - 生产者先写样本、再用 release 发布 `writeCount`；消费者 acquire 读到新的 `writeCount` 后才去读那些样本。
///   反方向同理：消费者读完样本再 release `readCount`，生产者 acquire 之后才覆盖那些位置。
/// - 存储在初始化时一次分配好，读写路径上没有分配、没有锁、没有引用计数之外的运行时调用，只有原子操作和 `memmove`。
public final class SampleRing: @unchecked Sendable {
    /// 容量（样本数），是 2 的幂。
    public let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Int16>
    private let writeCount = Atomic<Int>(0)
    private let readCount = Atomic<Int>(0)

    /// - Parameter minimumCapacity: 至少能放多少个样本；实际容量向上取到 2 的幂。
    public init(minimumCapacity: Int) {
        precondition(minimumCapacity > 0, "容量必须为正")
        var capacity = 1
        while capacity < minimumCapacity { capacity <<= 1 }
        self.capacity = capacity
        mask = capacity - 1
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        storage.deallocate()
    }

    /// 当前可读的样本数。任何线程都能调用，结果是瞬时近似值。
    public var availableToRead: Int {
        // 先读 readCount 再读 writeCount：writeCount 单调递增，这样差值不会是负的。
        let r = readCount.load(ordering: .acquiring)
        let w = writeCount.load(ordering: .acquiring)
        return min(max(w &- r, 0), capacity)
    }

    // MARK: - 生产者

    /// 生产者视角下还能写多少。
    public var availableToWrite: Int {
        let w = writeCount.load(ordering: .relaxed)
        let r = readCount.load(ordering: .acquiring)
        return capacity - (w &- r)
    }

    /// 写入尽可能多的样本，返回实际写入数（空间不够时只写前面一部分）。
    @discardableResult
    public func write(_ source: UnsafePointer<Int16>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let w = writeCount.load(ordering: .relaxed)
        let r = readCount.load(ordering: .acquiring)
        let n = min(count, capacity - (w &- r))
        guard n > 0 else { return 0 }
        let start = w & mask
        let first = min(n, capacity - start)
        (storage + start).update(from: source, count: first)
        if first < n {
            storage.update(from: source + first, count: n - first)
        }
        writeCount.store(w &+ n, ordering: .releasing)
        return n
    }

    @discardableResult
    public func write(_ source: UnsafeBufferPointer<Int16>) -> Int {
        guard let base = source.baseAddress else { return 0 }
        return write(base, count: source.count)
    }

    // MARK: - 消费者

    /// 读出最多 `count` 个样本，返回实际读出数。
    @discardableResult
    public func read(into destination: UnsafeMutablePointer<Int16>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let r = readCount.load(ordering: .relaxed)
        let w = writeCount.load(ordering: .acquiring)
        let n = min(count, w &- r)
        guard n > 0 else { return 0 }
        let start = r & mask
        let first = min(n, capacity - start)
        destination.update(from: storage + start, count: first)
        if first < n {
            (destination + first).update(from: storage, count: n - first)
        }
        readCount.store(r &+ n, ordering: .releasing)
        return n
    }

    /// 丢掉最旧的最多 `count` 个样本，返回实际丢掉的数量。
    @discardableResult
    public func discard(_ count: Int) -> Int {
        guard count > 0 else { return 0 }
        let r = readCount.load(ordering: .relaxed)
        let w = writeCount.load(ordering: .acquiring)
        let n = min(count, w &- r)
        guard n > 0 else { return 0 }
        readCount.store(r &+ n, ordering: .releasing)
        return n
    }

    /// 丢掉现有的全部样本，返回丢掉的数量。
    @discardableResult
    public func discardAll() -> Int {
        let r = readCount.load(ordering: .relaxed)
        let w = writeCount.load(ordering: .acquiring)
        guard w != r else { return 0 }
        readCount.store(w, ordering: .releasing)
        return w &- r
    }
}
