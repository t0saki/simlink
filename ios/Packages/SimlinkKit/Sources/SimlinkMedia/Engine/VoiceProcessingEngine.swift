#if os(iOS)
import AudioToolbox
import AVFAudio
import Foundation
import Synchronization

/// 真机上的语音引擎：直接用 `kAudioUnitSubType_VoiceProcessingIO`（回声消除、降噪、自动增益）收放音。
///
/// - 两个方向的客户端格式都是 8 kHz 单声道 Int16（输入总线的输出端、输出总线的输入端），硬件采样率由音频单元自己重采样。
/// - 渲染回调从抖动缓冲取对方的声音；输入回调用 `AudioUnitRender` 把麦克风样本取进预先分配的缓冲，送上行环形缓冲，
///   同时和刚播放的对方声音饱和相加写进录音环形缓冲。两个回调都是 `@convention(c)`，`refCon` 指向一个
///   `IOContext`（`@unchecked Sendable`）：回调里没有分配、没有锁、没有 Swift 并发、不跳 actor。
/// - 上行分帧在泵队列、录音落盘在录音队列（都是普通线程）上，见 `EngineCore`。
/// - 音频单元什么时候建、重建、重试由 `AudioUnitSupervisor` 决定（规则见那里）：建不起来不放弃，按递增间隔一直重试；
///   路由变化只在硬件格式（采样率、声道数）真的变了时才重建；媒体服务重置后等 app 重新设好会话类别再重建。
///   单元没建起来或重建期间，上行照常补静音帧。
/// - 不碰 `AVAudioSession` 的类别、模式和激活：`start()` 只能在系统激活会话之后调用（CallKit `didActivate`）。
///   只读会话的类别和硬件格式。
///
/// 控制操作（start / stop / 重建 / 静音）都在一条串行的控制队列上执行。
///
/// `@unchecked Sendable` 的依据：可变的控制状态（`observers`、`host` 里的音频单元、`supervisor` 的状态）只在控制队列上读写
/// （`deinit` 时已经没有别的引用）；对外可见的 `isRunning` 和统计是原子量；其余成员不可变或自身线程安全。
public final class VoiceProcessingEngine: VoiceEngine, @unchecked Sendable {
    private let core: EngineCore
    private let control = DispatchQueue(label: "SimlinkMedia.voice.control", qos: .userInitiated)
    private let controlKey = DispatchSpecificKey<Bool>()
    private let running = Atomic<Bool>(false)
    private let host: VoiceUnitHost
    private let supervisor: AudioUnitSupervisor

    // 以下只在控制队列上读写。
    private var observers: [any NSObjectProtocol] = []

    public init(jitter: JitterBuffer.Configuration = .init(), clock: any MediaClock = SystemMediaClock()) {
        core = EngineCore(pipeline: MediaPipeline(jitter: jitter), clock: clock, label: "SimlinkMedia.voice.pump")
        host = VoiceUnitHost(pipeline: core.pipeline)
        supervisor = AudioUnitSupervisor(host: host, timer: QueueSupervisorTimer(queue: control, clock: clock))
        control.setSpecific(key: controlKey, value: true)
    }

    deinit {
        // 正常应该先 stop()；这里兜底，免得音频单元拿着已经释放的 refCon。
        observers.forEach(NotificationCenter.default.removeObserver)
        host.teardownUnit()
        core.stopTimer()
    }

    // MARK: - VoiceEngine

    /// 开始收放。音频单元建不起来时不抛错：引擎照样进入运行状态（上行补静音帧），在后台按递增间隔重试，
    /// 失败次数见 `stats.audioUnitFailures`。已经在运行时，如果单元还没建起来就马上再试一次。
    public func start() throws {
        onControl { self.startLocked() }
    }

    public func stop() {
        onControl { self.stopLocked() }
    }

    public var isRunning: Bool {
        running.load(ordering: .acquiring)
    }

    public var isMuted: Bool {
        get { core.pipeline.muted.load(ordering: .relaxed) }
        set {
            core.pipeline.muted.store(newValue, ordering: .relaxed)
            control.async { [weak self] in self?.host.applyMute() }
        }
    }

    public func enqueueFarEnd(seq: UInt32, muLaw: UnsafeRawBufferPointer) {
        core.pipeline.jitter.enqueue(seq: seq, muLaw: muLaw, arrival: core.clock.now())
    }

    public var onMicFrame: (@Sendable (MicFrame) -> Void)? {
        get { core.onMicFrame }
        set { core.onMicFrame = newValue }
    }

    public var recordingSink: (any RecordingSink)? {
        get { core.recordingSink }
        set { core.recordingSink = newValue }
    }

    public var stats: VoiceEngineStats {
        VoiceEngineStats(
            playout: core.pipeline.jitter.stats,
            uplink: core.pipeline.uplinkStats,
            micOverflowSamples: core.pipeline.micOverflowSamples,
            rebuilds: supervisor.rebuilds,
            audioUnitFailures: supervisor.failureStreak
        )
    }

    // MARK: - 控制队列

    private func onControl<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: controlKey) == true { return try body() }
        return try control.sync(execute: body)
    }

    private func startLocked() {
        guard !running.load(ordering: .relaxed) else {
            supervisor.start()
            return
        }
        core.pipeline.jitter.startPlayout()
        observers = observeSession()
        running.store(true, ordering: .releasing)
        supervisor.start()
        core.startTimer()
    }

    private func stopLocked() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        running.store(false, ordering: .releasing)
        supervisor.stop()
        core.stopTimer()
        core.pipeline.reset()
    }

    // MARK: - 路由变化、媒体服务重置

    /// 通知只转给监管者，不看原因：要不要重建由它比较硬件格式决定。
    private func observeSession() -> [any NSObjectProtocol] {
        let center = NotificationCenter.default
        let route = center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.control.async { self.supervisor.routeDidChange() }
        }
        let reset = center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            MediaLog.engine.notice("媒体服务重置")
            self.control.async { self.supervisor.mediaServicesDidReset() }
        }
        return [route, reset]
    }

    // MARK: - 音频单元

    static let clientFormat = AudioStreamBasicDescription(
        mSampleRate: Double(VoiceFormat.sampleRate),
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
        mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0
    )

    private static let inputBus: AudioUnitElement = 1
    private static let outputBus: AudioUnitElement = 0

    static func makeUnit(pipeline: MediaPipeline) throws -> (AudioUnit, IOContext) {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_VoiceProcessingIO,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else { throw VoiceEngineError.componentUnavailable }
        var created: AudioUnit?
        try check(AudioComponentInstanceNew(component, &created), "new")
        guard let unit = created else { throw VoiceEngineError.componentUnavailable }

        do {
            var enable: UInt32 = 1
            let u32 = UInt32(MemoryLayout<UInt32>.size)
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, inputBus, &enable, u32), "enable input")
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, outputBus, &enable, u32), "enable output")

            var format = clientFormat
            let formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, inputBus, &format, formatSize), "mic format")
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, outputBus, &format, formatSize), "speaker format")

            // 麦克风数据渲染进我们自己预先分配的缓冲，不用音频单元再分配一份。
            var allocate: UInt32 = 0
            _ = AudioUnitSetProperty(unit, kAudioUnitProperty_ShouldAllocateBuffer, kAudioUnitScope_Output, inputBus, &allocate, u32)
            var maxFrames = UInt32(MediaPipeline.maxSlice)
            _ = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, u32)

            let context = IOContext(unit: unit, pipeline: pipeline)
            let refCon = Unmanaged.passUnretained(context).toOpaque()
            let callbackSize = UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            var input = AURenderCallbackStruct(inputProc: voiceInputCallback, inputProcRefCon: refCon)
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, inputBus, &input, callbackSize), "input callback")
            var render = AURenderCallbackStruct(inputProc: voiceRenderCallback, inputProcRefCon: refCon)
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, outputBus, &render, callbackSize), "render callback")

            try check(AudioUnitInitialize(unit), "initialize")
            do {
                try check(AudioOutputUnitStart(unit), "start")
            } catch {
                AudioUnitUninitialize(unit)
                throw error
            }
            return (unit, context)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    /// 停下、反初始化、销毁。`AudioOutputUnitStop` 返回后回调不会再被调用。
    static func dispose(_ unit: AudioUnit) {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw VoiceEngineError.audioUnit(step: step, status: status) }
    }
}

// MARK: - 音频单元的宿主

/// 持有当前的语音处理单元和回调上下文，替 `AudioUnitSupervisor` 执行建、拆。只在控制队列上使用。
private final class VoiceUnitHost: AudioUnitHost, @unchecked Sendable {
    let pipeline: MediaPipeline
    private var unit: AudioUnit?
    private var context: IOContext?

    init(pipeline: MediaPipeline) {
        self.pipeline = pipeline
    }

    func buildUnit() throws {
        teardownUnit()
        (unit, context) = try VoiceProcessingEngine.makeUnit(pipeline: pipeline)
        applyMute()
    }

    func teardownUnit() {
        if let unit { VoiceProcessingEngine.dispose(unit) }
        unit = nil
        // 音频单元销毁之后回调不会再来，这时才放掉回调用的上下文。
        context = nil
    }

    var hardwareFormat: HardwareFormat {
        let session = AVAudioSession.sharedInstance()
        return HardwareFormat(
            sampleRate: session.sampleRate,
            inputChannels: session.inputNumberOfChannels,
            outputChannels: session.outputNumberOfChannels
        )
    }

    var isSessionReady: Bool {
        AVAudioSession.sharedInstance().category == .playAndRecord
    }

    func applyMute() {
        guard let unit else { return }
        var value: UInt32 = pipeline.muted.load(ordering: .relaxed) ? 1 : 0
        let status = AudioUnitSetProperty(
            unit, kAUVoiceIOProperty_MuteOutput, kAudioUnitScope_Global, 1, &value, UInt32(MemoryLayout<UInt32>.size)
        )
        if status != noErr {
            // 输入回调里另有一层静音兜底，这里失败不影响上行和录音。
            MediaLog.engine.notice("设置语音单元静音失败：\(status, privacy: .public)")
        }
    }
}

// MARK: - 实时回调

/// 回调的上下文：一个音频单元一个，重建时换新的。音频线程上只读它的 `let` 成员。
///
/// `@unchecked Sendable` 的依据：创建后不再改动的 `let` 成员（音频单元句柄、流水线、预先分配的缓冲）；
/// 缓冲只在输入回调里使用，同一个音频单元的输入回调不会并发。
final class IOContext: @unchecked Sendable {
    let unit: AudioUnit
    let pipeline: MediaPipeline
    let micBuffer: UnsafeMutablePointer<Int16>
    let bufferList: UnsafeMutableAudioBufferListPointer

    init(unit: AudioUnit, pipeline: MediaPipeline) {
        self.unit = unit
        self.pipeline = pipeline
        micBuffer = .allocate(capacity: MediaPipeline.maxSlice)
        micBuffer.initialize(repeating: 0, count: MediaPipeline.maxSlice)
        bufferList = AudioBufferList.allocate(maximumBuffers: 1)
    }

    deinit {
        micBuffer.deallocate()
        free(bufferList.unsafeMutablePointer)
    }

    @inline(__always)
    func captureInput(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        bus: UInt32,
        frames: UInt32
    ) -> OSStatus {
        let count = Int(frames)
        guard count > 0, count <= MediaPipeline.maxSlice else { return noErr }
        // AudioUnitRender 会改 mDataByteSize，每次都重新填。
        bufferList[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 2, mData: UnsafeMutableRawPointer(micBuffer))
        let status = AudioUnitRender(unit, flags, timeStamp, bus, frames, bufferList.unsafeMutablePointer)
        guard status == noErr else { return status }
        pipeline.captureMic(micBuffer, count: count)
        return noErr
    }

    @inline(__always)
    func renderOutput(frames: UInt32, data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let data else { return noErr }
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        guard buffers.count > 0, let raw = buffers[0].mData else { return noErr }
        let capacity = Int(buffers[0].mDataByteSize) / 2
        let count = min(Int(frames), capacity)
        let output = raw.assumingMemoryBound(to: Int16.self)
        if count > 0 { pipeline.renderFarEnd(into: output, count: count) }
        // 声道多于一个时（不应该发生）其余声道放静音。
        if buffers.count > 1 {
            for i in 1..<buffers.count {
                if let other = buffers[i].mData { memset(other, 0, Int(buffers[i].mDataByteSize)) }
            }
        }
        return noErr
    }
}

/// 输入回调：麦克风有数据了。`_withUnsafeGuaranteedRef` 借用上下文，不做引用计数。
private let voiceInputCallback: AURenderCallback = { refCon, flags, timeStamp, bus, frames, _ in
    Unmanaged<IOContext>.fromOpaque(refCon)._withUnsafeGuaranteedRef {
        $0.captureInput(flags: flags, timeStamp: timeStamp, bus: bus, frames: frames)
    }
}

/// 渲染回调：扬声器要数据了。
private let voiceRenderCallback: AURenderCallback = { refCon, _, _, _, frames, data in
    Unmanaged<IOContext>.fromOpaque(refCon)._withUnsafeGuaranteedRef {
        $0.renderOutput(frames: frames, data: data)
    }
}
#endif
