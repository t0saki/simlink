/// 上行发出去的一帧。
public struct MicFrame: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// 麦克风的声音。
        case voice
        /// 静音中：μ-law 静音帧（全 `0xFF`）。
        case muted
        /// 麦克风没跟上节奏（音频单元重建中、刚启动）：补的静音帧。
        case filler
    }

    /// 这个方向从 0 起，每帧加一（`transport.md` 6.3）。
    public let sequence: UInt32
    /// 160 字节 μ-law。
    public let muLaw: [UInt8]
    public let kind: Kind

    public init(sequence: UInt32, muLaw: [UInt8], kind: Kind) {
        self.sequence = sequence
        self.muLaw = muLaw
        self.kind = kind
    }
}

public struct UplinkStats: Sendable, Equatable {
    public var framesSent = 0
    public var mutedFrames = 0
    public var fillerFrames = 0
    /// 麦克风比时钟快、积压过多时丢掉的样本。
    public var discardedMicSamples = 0
    /// 泵被耽搁太久（比如进程被挂起）后重新对齐节奏的次数。
    public var resyncs = 0

    public init() {}
}

/// 上行分帧：把麦克风环形缓冲切成 160 样本的帧，μ-law 编码，按 20 ms 的节奏交出去。
///
/// 节奏以时钟为准、以麦克风为主：
/// - 麦克风有整帧就发，最多比时钟排的进度超前 `leadFrames` 帧（麦克风的硬件时钟比本机时钟略快时不积压延迟）。
/// - 麦克风落后时钟超过 `lagFrames` 帧（音频单元重建、刚启动）就补静音帧，保证 home 那边每 20 ms 都收得到一帧。
/// - 静音时照常每 20 ms 发一帧 `0xFF`，麦克风的样本读出来丢掉。
/// - 缓冲里积压超过 `maxBacklogFrames` 帧就丢掉最旧的，延迟不会无限增长。
/// - 泵被耽搁超过 `resyncFrames` 帧时不补发一大串，而是重新对齐节奏。
///
/// 不是实时代码：在泵的队列上运行（或测试里直接调用），可以分配。
struct UplinkFramer {
    let frameSamples: Int
    let frameNanos: UInt64
    var leadFrames = 2
    var lagFrames = 2
    var maxBacklogFrames = 4
    var resyncFrames = 10

    private var anchor: UInt64?
    private var sent: Int64 = 0
    private var sequence: UInt32 = 0
    private var pcm: [Int16]
    private(set) var stats = UplinkStats()

    init(frameSamples: Int = VoiceFormat.frameSamples, sampleRate: Int = VoiceFormat.sampleRate) {
        self.frameSamples = frameSamples
        frameNanos = UInt64(frameSamples) * 1_000_000_000 / UInt64(sampleRate)
        pcm = Array(repeating: 0, count: frameSamples)
    }

    mutating func reset() {
        anchor = nil
        sent = 0
        sequence = 0
        stats = UplinkStats()
    }

    /// 推进到 `now`，把到期的帧交给 `emit`。
    mutating func tick(now: UInt64, ring: SampleRing, muted: Bool, emit: (MicFrame) -> Void) {
        guard let anchor else {
            // 第一拍：麦克风里在这之前的东西都不要。
            self.anchor = now
            ring.discardAll()
            emitDue(now: now, anchor: now, ring: ring, muted: muted, emit: emit)
            return
        }
        emitDue(now: now, anchor: anchor, ring: ring, muted: muted, emit: emit)
    }

    private mutating func emitDue(now: UInt64, anchor start: UInt64, ring: SampleRing, muted: Bool, emit: (MicFrame) -> Void) {
        var start = start
        // 第 k 帧（从 0 起）在 start + k × 20 ms 到期。
        var due = now >= start ? Int64((now - start) / frameNanos) + 1 : 0
        if due - sent > Int64(resyncFrames) {
            start = now &- UInt64(sent) * frameNanos
            anchor = start
            due = sent + 1
            stats.resyncs += 1
        }

        if muted {
            while sent < due {
                ring.discard(frameSamples)
                send(Array(repeating: MuLaw.silence, count: frameSamples), kind: .muted, emit: emit)
            }
        } else {
            while sent < due + Int64(leadFrames) {
                if ring.availableToRead >= frameSamples {
                    let payload = pcm.withUnsafeMutableBufferPointer { buffer in
                        ring.read(into: buffer.baseAddress!, count: frameSamples)
                        return MuLaw.encode(Array(buffer))
                    }
                    send(payload, kind: .voice, emit: emit)
                } else if due - sent > Int64(lagFrames) {
                    send(Array(repeating: MuLaw.silence, count: frameSamples), kind: .filler, emit: emit)
                } else {
                    break
                }
            }
        }

        let backlog = ring.availableToRead
        let limit = maxBacklogFrames * frameSamples
        if backlog > limit {
            // 留一帧，剩下最旧的丢掉。
            stats.discardedMicSamples += ring.discard(backlog - frameSamples)
        }
    }

    private mutating func send(_ payload: [UInt8], kind: MicFrame.Kind, emit: (MicFrame) -> Void) {
        emit(MicFrame(sequence: sequence, muLaw: payload, kind: kind))
        sequence &+= 1
        sent += 1
        stats.framesSent += 1
        switch kind {
        case .voice: break
        case .muted: stats.mutedFrames += 1
        case .filler: stats.fillerFrames += 1
        }
    }
}
