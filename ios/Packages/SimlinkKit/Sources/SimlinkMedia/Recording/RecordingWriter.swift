import AudioToolbox
import Foundation
import Synchronization

/// 通话录音的写入端：从引擎的录音队列拿到双方混好的 8 kHz 单声道样本，最后产出 `<callID>.m4a`（单声道 AAC）。
///
/// ## 为什么先写 CAF 再转 AAC
/// app 的录音文件是 m4a。m4a 的索引（`moov`）要等写完才落盘，进程在通话中被杀掉时文件放不出来。
/// 所以通话期间不直接写 m4a，而是往目标旁边的"暂存文件"（扩展名换成 `.caf`）里追加原始 PCM：
/// - CAF 的文件头和格式描述在开头一次写好，`data` 块的长度写成 -1（CAF 规范允许最后一个 `data` 块这样写，
///   意思是"直到文件末尾"）。之后只追加样本、从不回头改文件头，所以**任何时刻被杀掉，暂存文件都是一个合法的 CAF**，
///   最多少了最后一次写入的半个样本（读取方按整帧截断）。
/// - 每次 `append` 直接 `write(2)` 进内核，进程被杀不丢已写的数据；每攒约 5 秒和暂停、收尾时 `fsync`，掉电最多丢几秒。
/// - `end()` 时把暂存文件转码成 AAC，先写到同一卷上的临时目录，写完再 `rename(2)` 到目标位置（原子替换），
///   然后删掉暂存文件。转码中途被杀，目标位置不会出现半个 m4a，暂存文件还在。
/// - 被杀后留下的暂存文件可以用 `recover(spool:to:)` 转成 m4a 补救。app 的 `RecordingStore` 启动时会删掉
///   名字以 `.recording` 结尾的残留（暂存文件 `<id>.recording.caf` 也在其中）；想补救就在那之前调 `recover`。
///
/// 8 kHz 的电话语音没有 4 kHz 以上的内容，AAC 直接用 8 kHz、24 kbps（AAC 在 8 kHz 单声道下允许的最高码率），
/// 一小时约 11 MB；没必要像麦克风录音那样上采样到 16 kHz。
///
/// ## 和 app 里 `AudioCapturing` 的对应
/// app 的 `CallRecorder` 通过 `@MainActor protocol AudioCapturing { begin(url:) throws; pause(); resume() throws; end() }`
/// 驱动采集。这里的方法形状一一对应，但不在主 actor 上（引擎的录音队列会并发调用 `append`），app 里需要一层很薄的适配：
/// ```swift
/// @MainActor final class EngineRecordingCapture: AudioCapturing {
///     let writer = RecordingWriter()
///     init(engine: any VoiceEngine) { engine.recordingSink = writer }
///     func begin(url: URL) throws { try writer.begin(url: url) }
///     func pause() { writer.pause() }
///     func resume() throws { try writer.resume() }
///     func end() { do { try writer.end() } catch { /* 记日志：只记错误码 */ } }
/// }
/// ```
/// `end()` 会同步转码（一小时的通话在 Mac 上约零点几秒，见测试），`CallRecorder.finish()` 紧接着就 `commit` 改名，
/// 所以必须同步完成；嫌占主线程的话可以把 `end()` + `commit` 一起挪到后台再回主线程刷新列表。
/// 音频会话失效时 `CallRecorder` 会调 `pause()`，这里照常停写，重新激活后 `resume()` 接着写同一个文件。
public final class RecordingWriter: RecordingSink, Sendable {
    public struct Options: Sendable, Equatable {
        public var sampleRate = VoiceFormat.sampleRate
        public var aacBitRate = 24_000
        /// 攒够这么多字节就 `fsync` 一次（默认约 5 秒）。
        public var syncInterval = 80_000

        public init() {}
    }

    public enum WriterError: Error, Equatable {
        case alreadyRecording
        case notRecording
        case file(errno: Int32)
        case encoder(step: String, status: Int32)
    }

    public let options: Options
    private let state = Mutex<State>(State())

    private struct State {
        var destination: URL?
        var spool: CAFSpool?
        var isPaused = false
        var samples: Int64 = 0
    }

    public init(options: Options = Options()) {
        self.options = options
    }

    /// 暂存文件的位置：目标的扩展名换成 `caf`（目标本来就是 caf 时换成 `spool.caf`）。
    public static func spoolURL(for destination: URL) -> URL {
        let base = destination.deletingPathExtension()
        return destination.pathExtension.lowercased() == "caf"
            ? base.appendingPathExtension("spool.caf")
            : base.appendingPathExtension("caf")
    }

    /// 开始一个新文件（通话里第一次开始录音）。`url` 是最终 m4a 的位置。
    public func begin(url: URL) throws {
        try state.withLock { state in
            guard state.spool == nil else { throw WriterError.alreadyRecording }
            let spool = try CAFSpool(creating: Self.spoolURL(for: url), sampleRate: options.sampleRate)
            state = State(destination: url, spool: spool, isPaused: false, samples: 0)
        }
        MediaLog.recording.info("开始录音")
    }

    /// 暂停：之后送来的样本丢弃，文件留着。
    public func pause() {
        state.withLock { state in
            guard let spool = state.spool, !state.isPaused else { return }
            state.isPaused = true
            spool.sync()
        }
    }

    /// 继续写同一个文件。
    public func resume() throws {
        try state.withLock { state in
            guard state.spool != nil else { throw WriterError.notRecording }
            state.isPaused = false
        }
    }

    /// 收尾：转码成 AAC 写到 `begin` 给的位置，删掉暂存文件。没在录时是空操作。
    public func end() throws {
        let finished: (URL, CAFSpool)? = state.withLock { state in
            defer { state = State() }
            guard let destination = state.destination, let spool = state.spool else { return nil }
            return (destination, spool)
        }
        guard let (destination, spool) = finished else { return }
        spool.close()
        try Self.encode(spool: spool.url, to: destination, options: options)
        try? FileManager.default.removeItem(at: spool.url)
        MediaLog.recording.info("录音已收尾")
    }

    public var isRecording: Bool {
        state.withLock { $0.spool != nil && !$0.isPaused }
    }

    /// 已经写进文件的时长（不含暂停期间）。
    public var recordedDuration: Duration {
        .samples(Int(state.withLock { $0.samples }), at: options.sampleRate)
    }

    // MARK: - RecordingSink

    public func append(_ samples: UnsafeBufferPointer<Int16>) {
        guard !samples.isEmpty else { return }
        state.withLock { state in
            guard let spool = state.spool, !state.isPaused else { return }
            if spool.append(samples, syncInterval: options.syncInterval) {
                state.samples += Int64(samples.count)
            }
        }
    }

    // MARK: - 补救、转码

    /// 把上次被杀后留下的暂存文件转成 m4a，成功后删掉暂存文件。
    public static func recover(spool: URL, to destination: URL, options: Options = Options()) throws {
        try encode(spool: spool, to: destination, options: options)
        try? FileManager.default.removeItem(at: spool)
    }

    static func encode(spool: URL, to destination: URL, options: Options) throws {
        let directory = (try? FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true
        )) ?? FileManager.default.temporaryDirectory
        let temporary = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
        defer {
            try? FileManager.default.removeItem(at: temporary)
            if directory != FileManager.default.temporaryDirectory {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        try AACEncoder.transcode(from: spool, to: temporary, sampleRate: options.sampleRate, bitRate: options.aacBitRate)
        guard rename(temporary.path, destination.path) == 0 else {
            throw WriterError.file(errno: errno)
        }
    }
}

// MARK: - CAF 暂存文件

/// 只追加的 CAF 文件：16 位小端 PCM，`data` 块长度为 -1。只在 `RecordingWriter` 的锁里使用。
final class CAFSpool: @unchecked Sendable {
    let url: URL
    private var descriptor: Int32
    private var unsyncedBytes = 0

    init(creating url: URL, sampleRate: Int) throws {
        self.url = url
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw RecordingWriter.WriterError.file(errno: errno) }
        descriptor = fd
        let header = Self.header(sampleRate: Double(sampleRate))
        let ok = header.withUnsafeBytes { Self.writeAll(fd, $0) }
        guard ok else {
            let code = errno
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: url)
            throw RecordingWriter.WriterError.file(errno: code)
        }
        fsync(fd)
    }

    deinit {
        close()
    }

    /// 追加样本。返回是否写成功（磁盘满之类的错误只记日志，不打断通话）。
    func append(_ samples: UnsafeBufferPointer<Int16>, syncInterval: Int) -> Bool {
        guard descriptor >= 0 else { return false }
        #if _endian(big)
        let ok = samples.map(\.littleEndian).withUnsafeBytes { Self.writeAll(descriptor, $0) }
        #else
        let ok = Self.writeAll(descriptor, UnsafeRawBufferPointer(samples))
        #endif
        guard ok else {
            MediaLog.recording.error("写录音暂存文件失败：\(errno, privacy: .public)")
            return false
        }
        unsyncedBytes += samples.count * 2
        if unsyncedBytes >= syncInterval { sync() }
        return true
    }

    func sync() {
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        unsyncedBytes = 0
    }

    func close() {
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        Darwin.close(descriptor)
        descriptor = -1
    }

    private static func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
        guard var pointer = bytes.baseAddress else { return true }
        var remaining = bytes.count
        while remaining > 0 {
            let n = Darwin.write(fd, pointer, remaining)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            remaining -= n
            pointer += n
        }
        return true
    }

    /// 文件头（全部大端）：`caff` 头、`desc` 块、长度为 -1 的 `data` 块头和它的 editCount。
    static func header(sampleRate: Double) -> [UInt8] {
        var bytes: [UInt8] = []
        func fourCC(_ s: String) { bytes += Array(s.utf8) }
        func u16(_ v: UInt16) { bytes += [UInt8(v >> 8), UInt8(v & 0xFF)] }
        func u32(_ v: UInt32) { for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8((v >> UInt32(shift)) & 0xFF)) } }
        func u64(_ v: UInt64) { for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((v >> UInt64(shift)) & 0xFF)) } }

        fourCC("caff"); u16(1); u16(0)
        fourCC("desc"); u64(32)
        u64(sampleRate.bitPattern)
        fourCC("lpcm")
        u32(2) // kCAFLinearPCMFormatFlagIsLittleEndian
        u32(2) // mBytesPerPacket
        u32(1) // mFramesPerPacket
        u32(1) // mChannelsPerFrame
        u32(16) // mBitsPerChannel
        fourCC("data"); u64(UInt64.max) // -1：直到文件末尾
        u32(0) // mEditCount
        return bytes
    }
}

// MARK: - AAC

enum AACEncoder {
    /// 读任意 Core Audio 能读的文件，写成单声道 AAC 的 m4a。
    static func transcode(from source: URL, to destination: URL, sampleRate: Int, bitRate: Int) throws {
        var client = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0
        )
        var aac = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0
        )
        let formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

        var inputFile: ExtAudioFileRef?
        try check(ExtAudioFileOpenURL(source as CFURL, &inputFile), "open")
        guard let input = inputFile else { throw RecordingWriter.WriterError.encoder(step: "open", status: -1) }
        defer { ExtAudioFileDispose(input) }
        try check(ExtAudioFileSetProperty(input, kExtAudioFileProperty_ClientDataFormat, formatSize, &client), "input format")

        var outputFile: ExtAudioFileRef?
        try check(
            ExtAudioFileCreateWithURL(
                destination as CFURL, kAudioFileM4AType, &aac, nil, AudioFileFlags.eraseFile.rawValue, &outputFile
            ),
            "create"
        )
        guard let output = outputFile else { throw RecordingWriter.WriterError.encoder(step: "create", status: -1) }
        var disposed = false
        defer { if !disposed { ExtAudioFileDispose(output) } }
        try check(ExtAudioFileSetProperty(output, kExtAudioFileProperty_ClientDataFormat, formatSize, &client), "output format")
        setBitRate(output, bitRate)

        let capacity = 4_096
        let buffer = UnsafeMutablePointer<Int16>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        while true {
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(capacity * 2), mData: buffer)
            )
            var frames = UInt32(capacity)
            try check(ExtAudioFileRead(input, &frames, &list), "read")
            guard frames > 0 else { break }
            list.mBuffers.mDataByteSize = frames * 2
            try check(ExtAudioFileWrite(output, frames, &list), "write")
        }
        disposed = true
        // 关闭时才写 moov：这一步失败说明文件不完整。
        try check(ExtAudioFileDispose(output), "finalize")
    }

    /// 设码率：取出内部的转换器改属性，再让 ExtAudioFile 重新读一遍配置。失败时用编码器默认码率，不算错误。
    private static func setBitRate(_ file: ExtAudioFileRef, _ bitRate: Int) {
        var converter: AudioConverterRef?
        var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        guard ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &converter) == noErr,
              let converter else { return }
        var rate = UInt32(bitRate)
        guard AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, 4, &rate) == noErr else {
            MediaLog.recording.notice("AAC 码率设置失败，用默认码率")
            return
        }
        // 传一个空的配置（NULL 指针），ExtAudioFile 就会按转换器现在的属性重新配置。
        var config: UnsafeRawPointer? = nil
        _ = withUnsafeMutablePointer(to: &config) {
            ExtAudioFileSetProperty(file, kExtAudioFileProperty_ConverterConfig, UInt32(MemoryLayout<UnsafeRawPointer?>.size), $0)
        }
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw RecordingWriter.WriterError.encoder(step: step, status: status) }
    }
}
