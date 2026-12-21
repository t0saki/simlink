import Foundation
import Synchronization
import Testing
@testable import SimlinkMedia

@Suite("SPSC 环形缓冲")
struct SampleRingTests {
    @Test("容量取 2 的幂；写满后只写进能放下的部分；回绕后顺序不乱")
    func basics() {
        let ring = SampleRing(minimumCapacity: 6)
        #expect(ring.capacity == 8)
        let a: [Int16] = [1, 2, 3, 4, 5]
        #expect(a.withUnsafeBufferPointer { ring.write($0) } == 5)
        var out = [Int16](repeating: 0, count: 8)
        #expect(out.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: 3) } == 3)
        #expect(Array(out.prefix(3)) == [1, 2, 3])
        // 现在有 2 个，空 6 个；写 7 个只能写进 6 个，并且跨过末尾回绕。
        let b: [Int16] = [6, 7, 8, 9, 10, 11, 12]
        #expect(b.withUnsafeBufferPointer { ring.write($0) } == 6)
        #expect(ring.availableToRead == 8)
        #expect(ring.availableToWrite == 0)
        #expect(out.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: 8) } == 8)
        #expect(out == [4, 5, 6, 7, 8, 9, 10, 11])
        #expect(out.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: 8) } == 0)
    }

    @Test("丢弃：最多丢掉现有的；discardAll 清空")
    func discard() {
        let ring = SampleRing(minimumCapacity: 16)
        let a = [Int16](1...10)
        a.withUnsafeBufferPointer { _ = ring.write($0) }
        #expect(ring.discard(4) == 4)
        var out = [Int16](repeating: 0, count: 2)
        _ = out.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: 2) }
        #expect(out == [5, 6])
        #expect(ring.discard(100) == 4)
        #expect(ring.availableToRead == 0)
        a.withUnsafeBufferPointer { _ = ring.write($0) }
        #expect(ring.discardAll() == 10)
        #expect(ring.discardAll() == 0)
    }

    @Test("并发压力：一个生产者、一个消费者，随机块大小，序列完整无错位")
    func concurrentStress() async {
        let ring = SampleRing(minimumCapacity: 512)
        let total = 2_000_000
        let failures = Atomic<Int>(0)

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                var rng = SplitMix(seed: 1)
                var buffer = [Int16](repeating: 0, count: 300)
                var next = 0
                while next < total {
                    let n = min(Int(rng.next() % 300) + 1, total - next)
                    for i in 0..<n { buffer[i] = Int16(truncatingIfNeeded: next + i) }
                    var offset = 0
                    while offset < n {
                        let written = buffer.withUnsafeBufferPointer { ring.write($0.baseAddress! + offset, count: n - offset) }
                        offset += written
                        if written == 0 { await Task.yield() }
                    }
                    next += n
                }
            }
            group.addTask {
                var rng = SplitMix(seed: 2)
                var buffer = [Int16](repeating: 0, count: 300)
                var expected = 0
                while expected < total {
                    let want = Int(rng.next() % 300) + 1
                    let got = buffer.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: want) }
                    if got == 0 { await Task.yield(); continue }
                    for i in 0..<got where buffer[i] != Int16(truncatingIfNeeded: expected + i) {
                        failures.add(1, ordering: .relaxed)
                    }
                    expected += got
                }
            }
        }
        #expect(failures.load(ordering: .relaxed) == 0)
        #expect(ring.availableToRead == 0)
    }
}

/// 确定性的伪随机数（SplitMix64）。
struct SplitMix {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// [0, 1)
    mutating func unit() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}
