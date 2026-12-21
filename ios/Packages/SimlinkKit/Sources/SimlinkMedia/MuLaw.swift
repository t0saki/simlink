/// G.711 μ-law 编解码（ITU-T G.711，算法与 G.191 软件工具库 `g711.c` 的 `ulaw_compress` / `ulaw_expand` 一致）。
///
/// 输入输出都是 16 位线性 PCM。编码按 G.191 的约定只看高 14 位，负数取反码（`~x`），
/// 所以 -1 编成 0x7F（"负零"）、0 编成 0xFF；解码时两者都是 0。
///
/// 查表实现：编码表 64 KiB（每个 16 位输入一个字节），解码表 256 项。表在第一次用到时建好；
/// 编解码只在网络线程和上行泵上发生，不在实时音频线程上，懒加载的一次性初始化不会卡住渲染。
public enum MuLaw {
    /// μ-law 的静音码（解码为 0）。静音时上行发的就是它。
    public static let silence: UInt8 = 0xFF

    @inlinable
    public static func encode(_ sample: Int16) -> UInt8 {
        encodeTable[Int(UInt16(bitPattern: sample))]
    }

    @inlinable
    public static func decode(_ code: UInt8) -> Int16 {
        decodeTable[Int(code)]
    }

    /// 批量编码：`output` 至少要有 `samples.count` 个位置。
    public static func encode(_ samples: UnsafeBufferPointer<Int16>, into output: UnsafeMutablePointer<UInt8>) {
        encodeTable.withUnsafeBufferPointer { table in
            for i in 0..<samples.count {
                output[i] = table[Int(UInt16(bitPattern: samples[i]))]
            }
        }
    }

    /// 批量解码：`output` 至少要有 `codes.count` 个位置。
    public static func decode(_ codes: UnsafeRawBufferPointer, into output: UnsafeMutablePointer<Int16>) {
        decodeTable.withUnsafeBufferPointer { table in
            for i in 0..<codes.count {
                output[i] = table[Int(codes[i])]
            }
        }
    }

    public static func encode(_ samples: [Int16]) -> [UInt8] {
        samples.withUnsafeBufferPointer { input in
            [UInt8](unsafeUninitializedCapacity: input.count) { buffer, count in
                encode(input, into: buffer.baseAddress!)
                count = input.count
            }
        }
    }

    public static func decode(_ codes: [UInt8]) -> [Int16] {
        codes.withUnsafeBytes { input in
            [Int16](unsafeUninitializedCapacity: input.count) { buffer, count in
                decode(input, into: buffer.baseAddress!)
                count = input.count
            }
        }
    }

    // MARK: - 表

    @usableFromInline
    static let encodeTable: [UInt8] = (0...0xFFFF).map { referenceEncode(Int16(bitPattern: UInt16($0))) }

    @usableFromInline
    static let decodeTable: [Int16] = (0...0xFF).map { referenceDecode(UInt8($0)) }

    // MARK: - 参考算法（只用来建表，测试里也直接对照）

    /// G.191 `ulaw_compress`，逐位照搬。
    static func referenceEncode(_ sample: Int16) -> UInt8 {
        let x = Int32(sample)
        // 负数取反码再右移：-1 与 0 落在同一个量化区间，只差符号位。
        var magnitude = (x < 0 ? (~x) >> 2 : x >> 2) + 33
        if magnitude > 0x1FFF { magnitude = 0x1FFF }
        var i = magnitude >> 6
        var segment: Int32 = 1
        while i != 0 {
            segment += 1
            i >>= 1
        }
        let high = 0x08 - segment
        let low = 0x0F - ((magnitude >> segment) & 0x0F)
        var out = (high << 4) | low
        if x >= 0 { out |= 0x80 }
        return UInt8(truncatingIfNeeded: out)
    }

    /// G.191 `ulaw_expand`。
    static func referenceDecode(_ code: UInt8) -> Int16 {
        let sign: Int32 = code < 0x80 ? -1 : 1
        let inverted = ~Int32(code)
        let exponent = (inverted >> 4) & 0x07
        let mantissa = inverted & 0x0F
        let step: Int32 = 4 << (exponent + 1)
        let magnitude = (Int32(0x80) << exponent) + step * mantissa + step / 2 - 4 * 33
        return Int16(sign * magnitude)
    }
}
