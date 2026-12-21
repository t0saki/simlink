import Foundation
import os

// 日志约束同 SimlinkCore：不记号码、token、密钥；音频内容当然也不记。
// 实时音频线程上一律不写日志（os_log 可能分配内存、加锁）。

enum MediaLog {
    static let engine = Logger(subsystem: "SimlinkKit", category: "media.engine")
    static let recording = Logger(subsystem: "SimlinkKit", category: "media.recording")
}

/// 通话音频的固定格式：G.711 μ-law，8 kHz 单声道，20 ms 一帧（`transport.md` 6.3）。
public enum VoiceFormat {
    public static let sampleRate = 8_000
    public static let frameSamples = 160
    public static let frameDuration: Duration = .milliseconds(20)
}

extension Duration {
    /// 整数纳秒（截断）。音频里用到的时长都远小于 292 年，不会溢出。
    var nanoseconds: Int64 {
        let c = components
        return c.seconds * 1_000_000_000 + c.attoseconds / 1_000_000_000
    }

    /// 按采样率折成样本数（截断）。
    func samples(at rate: Int) -> Int {
        Int(nanoseconds * Int64(rate) / 1_000_000_000)
    }

    /// 样本数折成时长。
    static func samples(_ count: Int, at rate: Int) -> Duration {
        .nanoseconds(Int64(count) * 1_000_000_000 / Int64(rate))
    }
}
