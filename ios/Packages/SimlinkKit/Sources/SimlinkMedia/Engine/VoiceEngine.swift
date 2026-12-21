import Foundation

/// 通话的语音引擎：对方的声音进来播放，本机麦克风的声音分帧编码送出去，顺带把双方混音交给录音。
///
/// 用法（app 的通话路径）：
/// 1. 通话通道收到音频帧就调 `enqueueFarEnd(seq:muLaw:)`。音频会话还没激活时也可以调：只保留最近约 200 ms。
/// 2. 系统激活音频会话后（CallKit 的 `didActivate`，或 app 内界面模式里自己激活后）调 `start()`。
///    引擎**不碰** `AVAudioSession` 的类别和激活，那是 app 里 `CallAudioSession` 的事。
/// 3. `onMicFrame` 每 20 ms 收到一帧上行（160 字节 μ-law），在引擎自己的队列上调用，不在主线程。
///    静音时照常发静音帧。
/// 4. 通话结束或会话失效时调 `stop()`：音频单元完全拆掉，缓冲、统计、上行 seq 全部清零，下一通从干净的状态开始。
///
/// 所有方法都可以在任意线程调用（不要求主线程），但 `enqueueFarEnd` 同一时刻只能有一个调用方（单生产者）。
/// 不要在 `onMicFrame` 回调里同步调用 `stop()`。
public protocol VoiceEngine: AnyObject, Sendable {
    /// 建好音频单元并开始收放。已经在运行时是空操作（真机引擎在音频单元还没建起来时会借这次调用马上再试一次）。
    func start() throws
    /// 停下并拆掉音频单元，回到初始状态。没在运行时也会清掉缓冲。
    func stop()
    var isRunning: Bool { get }
    /// 静音：上行改发静音帧，录音里也只剩对方的声音。
    var isMuted: Bool { get set }
    /// 收到一帧下行音频（`transport.md` 6.1 类型 `0x02` 去掉 seq 之后的部分）。
    func enqueueFarEnd(seq: UInt32, muLaw: UnsafeRawBufferPointer)
    /// 上行帧的去处。在引擎的泵队列上调用。
    var onMicFrame: (@Sendable (MicFrame) -> Void)? { get set }
    /// 录音的去处（通常是 `RecordingWriter`）。为 nil 时混音直接丢弃。
    var recordingSink: (any RecordingSink)? { get set }
    var stats: VoiceEngineStats { get }
}

extension VoiceEngine {
    public func enqueueFarEnd(seq: UInt32, muLaw: some ContiguousBytes) {
        muLaw.withUnsafeBytes { enqueueFarEnd(seq: seq, muLaw: $0) }
    }
}

/// 接收录音混音的一方。在引擎的录音队列（非实时，和上行的泵队列分开：这里卡住不耽误上行）上调用，样本是 8 kHz 单声道 Int16，双方已经混好。
public protocol RecordingSink: AnyObject, Sendable {
    func append(_ samples: UnsafeBufferPointer<Int16>)
}

public struct VoiceEngineStats: Sendable, Equatable {
    public var playout: JitterBufferStats
    public var uplink: UplinkStats
    /// 输入回调写上行缓冲时放不下而丢掉的样本（泵被耽搁了）。
    public var micOverflowSamples: Int
    /// 因为硬件格式变化、媒体服务重置或之前建失败而重建音频单元的次数。
    public var rebuilds: Int
    /// 音频单元连续建不起来的次数（引擎在后台按递增间隔重试）。0 表示正常；一直不为 0 说明这通电话没有声音。
    public var audioUnitFailures: Int

    public init(
        playout: JitterBufferStats = .init(), uplink: UplinkStats = .init(), micOverflowSamples: Int = 0, rebuilds: Int = 0,
        audioUnitFailures: Int = 0
    ) {
        self.playout = playout
        self.uplink = uplink
        self.micOverflowSamples = micOverflowSamples
        self.rebuilds = rebuilds
        self.audioUnitFailures = audioUnitFailures
    }
}

public enum VoiceEngineError: Error, Equatable {
    /// 找不到语音处理音频单元。
    case componentUnavailable
    /// 某个 Core Audio 调用失败。`step` 是给日志看的步骤名。
    case audioUnit(step: String, status: Int32)
}
