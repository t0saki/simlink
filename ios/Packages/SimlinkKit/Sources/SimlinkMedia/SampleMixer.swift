/// 录音混音：把对方的声音和本机麦克风（处理后）逐样本相加，溢出时饱和而不是回绕。
///
/// 在实时音频线程上调用：只有整数运算，没有分配。
public enum SampleMixer {
    @inline(__always)
    public static func saturatingAdd(_ a: Int16, _ b: Int16) -> Int16 {
        let sum = Int32(a) + Int32(b)
        return sum > Int32(Int16.max) ? .max : (sum < Int32(Int16.min) ? .min : Int16(truncatingIfNeeded: sum))
    }

    /// `output[i] = a[i] + b[i]`（饱和）。`b` 为 nil 时当作全零。`output` 可以就是 `a` 或 `b`。
    public static func mix(
        _ a: UnsafePointer<Int16>,
        _ b: UnsafePointer<Int16>?,
        count: Int,
        into output: UnsafeMutablePointer<Int16>
    ) {
        guard count > 0 else { return }
        guard let b else {
            if UnsafePointer(output) != a { output.update(from: a, count: count) }
            return
        }
        for i in 0..<count {
            output[i] = saturatingAdd(a[i], b[i])
        }
    }
}
