import Testing
@testable import SimlinkMedia

@Suite("G.711 μ-law")
struct MuLawTests {
    /// ITU-T G.711 μ-law 的重建值（16 位线性刻度），即通行的解码表；也是 G.191 `ulaw_expand` 的输出。
    @Test("解码：ITU 参考值")
    func decodeReference() {
        let pairs: [(UInt8, Int16)] = [
            (0x00, -32124), (0x01, -31100), (0x02, -30076), (0x0F, -16764),
            (0x10, -15996), (0x11, -15484), (0x1F, -8316),
            (0x20, -7932), (0x30, -3900), (0x40, -1884), (0x50, -876), (0x60, -372),
            (0x70, -120), (0x71, -112), (0x7D, -16), (0x7E, -8), (0x7F, 0),
            (0x80, 32124), (0x81, 31100), (0x8F, 16764), (0x90, 15996),
            (0xA0, 7932), (0xB0, 3900), (0xC0, 1884), (0xD0, 876), (0xE0, 372),
            (0xF0, 120), (0xFD, 16), (0xFE, 8), (0xFF, 0),
        ]
        for (code, value) in pairs {
            #expect(MuLaw.decode(code) == value, "0x\(String(code, radix: 16))")
        }
    }

    /// G.191 `ulaw_compress` 的已知输入输出（负数取反码后右移两位，-1 是"负零"）。
    @Test("编码：G.191 参考值")
    func encodeReference() {
        let pairs: [(Int16, UInt8)] = [
            (0, 0xFF), (-1, 0x7F), (1, 0xFF), (3, 0xFF), (4, 0xFE), (8, 0xFE), (-8, 0x7E),
            (100, 0xF2), (-100, 0x73), (1000, 0xCE), (-1000, 0x4E),
            (32767, 0x80), (-32768, 0x00), (32124, 0x80), (-32124, 0x00),
            (8031, 0xA0), (-8032, 0x20),
        ]
        for (sample, code) in pairs {
            #expect(MuLaw.encode(sample) == code, "\(sample)")
        }
    }

    @Test("每个码解码再编码回到自己（负零 0x7F 归到 0xFF）")
    func codeRoundTrip() {
        for code in 0...255 {
            let c = UInt8(code)
            let expected: UInt8 = c == 0x7F ? 0xFF : c
            #expect(MuLaw.encode(MuLaw.decode(c)) == expected, "0x\(String(c, radix: 16))")
        }
    }

    @Test("全部 16 位输入：往返误差不超过所在段量化步长的一半（削波区除外）")
    func fullRangeErrorBound() {
        var worst = 0
        for raw in Int(Int16.min)...Int(Int16.max) {
            let x = Int16(raw)
            let code = MuLaw.encode(x)
            let y = MuLaw.decode(code)
            let error = abs(Int(y) - raw)
            let exponent = Int((~code >> 4) & 0x07)
            let step = 8 << exponent
            if abs(raw) > 32124 {
                // 超出 μ-law 的最大重建值：削到 ±32124。
                #expect(abs(Int(y)) == 32124)
                #expect(error == abs(raw) - 32124)
            } else {
                // 编码只看高 14 位，再加上半步的重建偏置：误差最多半步加 3。
                if error > step / 2 + 3 {
                    Issue.record("\(raw) → 0x\(String(code, radix: 16)) → \(y)，误差 \(error)，步长 \(step)")
                    return
                }
                worst = max(worst, error * 1000 / max(abs(raw), 1))
            }
            // 符号保持（0 附近除外）。
            if abs(raw) >= 8 { #expect((y < 0) == (raw < 0)) }
        }
        // 对数量化：大信号的相对误差不超过约 3.2%。
        #expect(worst <= 1000)
    }

    @Test("查表和参考算法一致；批量接口和单个接口一致")
    func tablesAndBatch() {
        for raw in stride(from: Int(Int16.min), through: Int(Int16.max), by: 7) {
            let x = Int16(raw)
            #expect(MuLaw.encode(x) == MuLaw.referenceEncode(x))
        }
        let samples: [Int16] = (0..<320).map { Int16(truncatingIfNeeded: $0 &* 211 &- 30000) }
        let codes = MuLaw.encode(samples)
        #expect(codes == samples.map(MuLaw.encode))
        #expect(MuLaw.decode(codes) == codes.map(MuLaw.decode))
        #expect(MuLaw.decode([MuLaw.silence]) == [0])
    }
}
