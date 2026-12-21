import Foundation

// Noise 之上的纯编解码（docs/transport.md 4.3、4.4、5.2）：密封帧填充、`x` 通道的请求/响应体与信封、
// 事件流的分块。这里不碰网络、不持有会话。解码函数把输入当作不可信数据：只抛 `SealError`，不崩溃。

// MARK: - 密封帧（4.3）

/// 密封帧：`len(4, 大端) ‖ 内容 ‖ 填充的 0`，总长取不小于它的最小档。
public enum SealedFrame {
    public static let headerLength = 4
    /// 填充后的合理性上限。协议允许 64 KiB 的任意整数倍，上限防止坏长度变成巨大的分配。
    public static let maxPaddedLength = 64 << 20
    public static let maxContentLength = maxPaddedLength - headerLength
    static let buckets = [256, 1024, 4096, 16384, 65536]
    static let bucketStep = 65536

    /// 内容 `contentLength` 字节时填充后的总长。
    public static func paddedLength(contentLength: Int) throws(SealError) -> Int {
        guard contentLength >= 0, contentLength <= maxContentLength else { throw .tooLarge }
        let need = headerLength + contentLength
        for b in buckets where need <= b { return b }
        return (need + bucketStep - 1) / bucketStep * bucketStep
    }

    public static func pad(_ content: Data) throws(SealError) -> Data {
        var out = Data()
        try append(content, to: &out)
        return out
    }

    /// 把 `content` 的填充帧接在 `out` 后面（通话控制消息前面还有一个类型字节）。
    static func append(_ content: Data, to out: inout Data) throws(SealError) {
        let size = try paddedLength(contentLength: content.count)
        out.reserveCapacity(out.count + size)
        appendUInt32(UInt32(content.count), to: &out)
        out.append(content)
        out.append(Data(repeating: 0, count: size - headerLength - content.count))
    }

    /// 取出内容。要求声明的长度放得下、填充全为 0；不要求总长恰好落在档位上
    /// （帧已经过 AEAD 认证，和 Go 侧一致，给以后加大填充留余地）。
    public static func unpad(_ frame: Data) throws(SealError) -> Data {
        guard frame.count >= headerLength else { throw .truncated }
        let start = frame.startIndex
        let n = Int(readUInt32(frame, at: start))
        let body = start + headerLength
        guard n <= frame.endIndex - body else { throw .truncated }
        let contentEnd = body + n
        if frame[contentEnd...].contains(where: { $0 != 0 }) {
            throw .malformed("填充不是全 0")
        }
        return Data(frame[body..<contentEnd])
    }
}

// MARK: - 大端整数

func appendUInt16(_ v: UInt16, to out: inout Data) {
    out.append(UInt8(truncatingIfNeeded: v >> 8))
    out.append(UInt8(truncatingIfNeeded: v))
}

func appendUInt32(_ v: UInt32, to out: inout Data) {
    for shift in stride(from: 24, through: 0, by: -8) {
        out.append(UInt8(truncatingIfNeeded: v >> UInt32(shift)))
    }
}

func appendUInt64(_ v: UInt64, to out: inout Data) {
    for shift in stride(from: 56, through: 0, by: -8) {
        out.append(UInt8(truncatingIfNeeded: v >> UInt64(shift)))
    }
}

/// 调用方保证 `[i, i+2)` 在范围内。
func readUInt16(_ d: Data, at i: Data.Index) -> UInt16 {
    UInt16(d[i]) << 8 | UInt16(d[i + 1])
}

func readUInt32(_ d: Data, at i: Data.Index) -> UInt32 {
    (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(d[i + $1]) }
}

func readUInt64(_ d: Data, at i: Data.Index) -> UInt64 {
    (0..<8).reduce(UInt64(0)) { $0 << 8 | UInt64(d[i + $1]) }
}

// MARK: - 信封（4.4）

/// 密封请求/响应的内容：`头部长度(2, 大端) ‖ 头部 JSON ‖ 原样的 body`。
enum SealedEnvelope {
    static let maxHeaderLength = 0xFFFF

    /// 请求头部 `{"m": 方法, "p": 相对根地址的路径加查询串, "h": {小写头部名: 值}}`。
    struct RequestHeader: Codable, Hashable, Sendable {
        var method: String
        var path: String
        var headers: [String: String]?

        enum CodingKeys: String, CodingKey {
            case method = "m"
            case path = "p"
            case headers = "h"
        }
    }

    /// 响应头部 `{"s": 状态码, "h": {…}}`。
    struct ResponseHeader: Codable, Hashable, Sendable {
        var status: Int
        var headers: [String: String]?

        enum CodingKeys: String, CodingKey {
            case status = "s"
            case headers = "h"
        }
    }

    static func encode(headerJSON: Data, body: Data) throws(SealError) -> Data {
        guard headerJSON.count <= maxHeaderLength else { throw .tooLarge }
        var out = Data(capacity: 2 + headerJSON.count + body.count)
        appendUInt16(UInt16(headerJSON.count), to: &out)
        out.append(headerJSON)
        out.append(body)
        return out
    }

    /// 拆成 (头部 JSON, body)。头部必须是一个 JSON 对象。
    static func split(_ data: Data) throws(SealError) -> (header: Data, body: Data) {
        guard data.count >= 2 else { throw .truncated }
        let n = Int(readUInt16(data, at: data.startIndex))
        let start = data.startIndex + 2
        guard n <= data.endIndex - start else { throw .truncated }
        let header = Data(data[start..<(start + n)])
        guard header.first(where: { !isJSONWhitespace($0) }) == UInt8(ascii: "{") else {
            throw .malformed("信封头部不是 JSON 对象")
        }
        return (header, Data(data[(start + n)...]))
    }

    static func encodeRequest(_ header: RequestHeader, body: Data) throws(SealError) -> Data {
        guard !header.method.isEmpty, header.path.hasPrefix("/") else { throw .malformed("请求头部无效") }
        guard let json = try? HTTPTransport.makeEncoder().encode(header) else { throw .malformed("请求头部编码失败") }
        return try encode(headerJSON: json, body: body)
    }

    static func decodeRequest(_ data: Data) throws(SealError) -> (RequestHeader, Data) {
        let (raw, body) = try split(data)
        guard var h = try? JSONDecoder().decode(RequestHeader.self, from: raw) else {
            throw .malformed("请求头部 JSON 无效")
        }
        guard !h.method.isEmpty, h.path.hasPrefix("/") else { throw .malformed("请求头部无效") }
        h.headers = try lowercased(h.headers)
        return (h, body)
    }

    static func encodeResponse(_ header: ResponseHeader, body: Data) throws(SealError) -> Data {
        guard (100...599).contains(header.status) else { throw .malformed("状态码无效") }
        guard let json = try? HTTPTransport.makeEncoder().encode(header) else { throw .malformed("响应头部编码失败") }
        return try encode(headerJSON: json, body: body)
    }

    static func decodeResponse(_ data: Data) throws(SealError) -> (ResponseHeader, Data) {
        let (raw, body) = try split(data)
        guard var h = try? JSONDecoder().decode(ResponseHeader.self, from: raw) else {
            throw .malformed("响应头部 JSON 无效")
        }
        guard (100...599).contains(h.status) else { throw .malformed("状态码无效") }
        h.headers = try lowercased(h.headers)
        return (h, body)
    }

    /// 头部名统一转小写；大小写不同的同名头部有歧义，按格式错误处理（与 Go 侧一致）。
    private static func lowercased(_ h: [String: String]?) throws(SealError) -> [String: String]? {
        guard let h, !h.isEmpty else { return nil }
        var out: [String: String] = [:]
        for (k, v) in h {
            let lk = k.lowercased()
            guard out[lk] == nil else { throw .malformed("重复的头部") }
            out[lk] = v
        }
        return out
    }
}

func isJSONWhitespace(_ b: UInt8) -> Bool {
    b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
}

/// 内容是不是一个合法的 JSON 对象（通话控制消息、信封头部用）。
func isJSONObject(_ data: Data) -> Bool {
    guard data.first(where: { !isJSONWhitespace($0) }) == UInt8(ascii: "{") else { return false }
    return (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
}

// MARK: - `x` 通道的请求体与响应体（4.4）

enum XChannel {
    static let sessionUnknown: UInt8 = 0x00
    static let handshake: UInt8 = 0x01
    static let request: UInt8 = 0x02
    static let sidLength = 8
    /// `0x02 ‖ sid(8) ‖ n(8)`
    static let requestHeaderLength = 1 + sidLength + 8
    static let minSealedLength = SealedFrame.headerLength + Noise.tagLength

    /// 握手的回复载荷 `{"sid": "<16 个十六进制字符>", "ttl": 秒}`。
    struct SessionInfo: Hashable, Sendable {
        var sid: Data
        var ttl: Int

        init(sid: Data, ttl: Int) {
            self.sid = sid
            self.ttl = ttl
        }

        init(json: Data) throws(SealError) {
            struct Wire: Decodable {
                var sid: String?
                var ttl: Int?
            }
            guard let w = try? JSONDecoder().decode(Wire.self, from: json),
                  let text = w.sid, let ttl = w.ttl, ttl > 0,
                  let sid = Data(hex: text), sid.count == XChannel.sidLength
            else { throw .malformed("会话信息无效") }
            self.init(sid: sid, ttl: ttl)
        }

        func json() -> Data {
            Data(#"{"sid":"\#(sid.hexString)","ttl":\#(ttl)}"#.utf8)
        }
    }

    static func requestAD(sid: Data) -> Data { sid + Data([0x71]) }
    static func responseAD(sid: Data) -> Data { sid + Data([0x72]) }

    static func handshakeBody(message1: Data) -> Data {
        Data([handshake]) + message1
    }

    /// 完整的请求体 `0x02 ‖ sid ‖ n ‖ AEAD(c2h, n, sid ‖ 0x71, Pad(content))`。
    static func sealRequest(c2h: NoiseCipherState, sid: Data, n: UInt64, content: Data) throws(SealError) -> Data {
        let frame = try SealedFrame.pad(content)
        var out = Data(capacity: requestHeaderLength + frame.count + Noise.tagLength)
        out.append(request)
        out.append(sid)
        appendUInt64(n, to: &out)
        out.append(try c2h.encrypt(nonce: n, ad: requestAD(sid: sid), plaintext: frame))
        return out
    }

    /// 解开 `n` 号请求的响应。`0x00` 单字节响应抛 `SessionUnknown`，由调用方重新握手。
    static func openResponse(h2c: NoiseCipherState, sid: Data, n: UInt64, body: Data) throws(XResponseError) -> Data {
        if isSessionUnknown(body) { throw .sessionUnknown }
        guard body.count >= minSealedLength else { throw .seal(.truncated) }
        do {
            let frame = try h2c.decrypt(nonce: n, ad: responseAD(sid: sid), ciphertext: body)
            return try SealedFrame.unpad(frame)
        } catch {
            throw .seal(error)
        }
    }

    static func sealResponse(h2c: NoiseCipherState, sid: Data, n: UInt64, content: Data) throws(SealError) -> Data {
        try h2c.encrypt(nonce: n, ad: responseAD(sid: sid), plaintext: try SealedFrame.pad(content))
    }

    static func isSessionUnknown(_ body: Data) -> Bool {
        body.count == 1 && body.first == sessionUnknown
    }

    /// 应答方（测试里的假 home）拆请求体。只检查分帧，认证交给 Noise。
    enum ParsedRequest: Sendable {
        case handshake(message1: Data)
        case sealed(sid: Data, n: UInt64, ciphertext: Data)
    }

    static func parseRequest(_ body: Data) throws(SealError) -> ParsedRequest {
        guard let type = body.first else { throw .truncated }
        let s = body.startIndex
        switch type {
        case handshake:
            guard body.count > 1 else { throw .truncated }
            guard body.count - 1 <= Noise.maxHandshakeMessageLength else { throw .tooLarge }
            return .handshake(message1: Data(body[(s + 1)...]))
        case request:
            guard body.count >= requestHeaderLength + minSealedLength else { throw .truncated }
            return .sealed(
                sid: Data(body[(s + 1)..<(s + 1 + sidLength)]),
                n: readUInt64(body, at: s + 1 + sidLength),
                ciphertext: Data(body[(s + requestHeaderLength)...])
            )
        default:
            throw .unknownType(type)
        }
    }
}

enum XResponseError: Error, Hashable, Sendable {
    case sessionUnknown
    case seal(SealError)
}

// MARK: - 事件流分块（5.2）

/// `块 = 长度(4, 大端) ‖ 字节`。增量解码：字节可以任意切开喂进来。
struct ChunkDecoder: Sendable {
    static let headerLength = 4

    let maxChunkLength: Int
    private var buffer = Data()

    init(maxChunkLength: Int) {
        self.maxChunkLength = maxChunkLength
    }

    static func encode(_ payload: Data) -> Data {
        var out = Data(capacity: headerLength + payload.count)
        appendUInt32(UInt32(payload.count), to: &out)
        out.append(payload)
        return out
    }

    /// 缓冲里是否有没凑齐的半块（流在这里结束就是被截断了）。
    var hasPartialChunk: Bool { !buffer.isEmpty }

    /// 喂一个字节；凑齐一块时返回它。
    mutating func append(_ byte: UInt8) throws(SealError) -> Data? {
        buffer.append(byte)
        return try take()
    }

    /// 喂一段字节，返回其中凑齐的所有块。
    mutating func append(_ bytes: Data) throws(SealError) -> [Data] {
        buffer.append(bytes)
        var out: [Data] = []
        while let c = try take() { out.append(c) }
        return out
    }

    private mutating func take() throws(SealError) -> Data? {
        guard buffer.count >= Self.headerLength else { return nil }
        let n = Int(readUInt32(buffer, at: buffer.startIndex))
        guard n <= maxChunkLength else { throw .tooLarge }
        guard buffer.count >= Self.headerLength + n else { return nil }
        let start = buffer.startIndex + Self.headerLength
        let chunk = Data(buffer[start..<(start + n)])
        buffer = Data(buffer[(start + n)...])
        return chunk
    }
}

// MARK: - hex

extension Data {
    /// 小写十六进制。
    var hexString: String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(count * 2)
        for b in self {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// 解十六进制（大小写都行）；长度为奇数或有非法字符返回 nil。
    init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        func value(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: c - 0x30
            case 0x61...0x66: c - 0x61 + 10
            case 0x41...0x46: c - 0x41 + 10
            default: nil
            }
        }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = value(chars[i]), let lo = value(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        self = out
    }
}
