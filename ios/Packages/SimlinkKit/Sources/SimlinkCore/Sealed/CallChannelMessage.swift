import Foundation

/// 通话通道（`c`）的一条明文消息（docs/transport.md 6.1）。
///
/// 密封模式下它是 `NoiseChannelSession` 解密后的明文；明文模式（6.6）下它直接就是 WebSocket 二进制消息。
/// - 控制：`0x01 ‖ Pad(JSON 对象)`。类型字节在填充档位之外，所以短控制消息的明文是 257 字节。
/// - 音频：`0x02 ‖ seq(4, 大端) ‖ 编码后的音频`，不填充。
public enum CallChannelMessage: Hashable, Sendable {
    /// 控制消息，内容是一个 JSON 对象的原始字节（6.2）。
    case control(Data)
    /// 一帧音频。`seq` 每个方向各自从 0 起；`payload` 现在是 160 字节 μ-law。
    case audio(seq: UInt32, payload: Data)

    public static let controlType: UInt8 = 0x01
    public static let audioType: UInt8 = 0x02
    /// 音频消息的头：类型(1) ‖ seq(4)。
    public static let audioHeaderLength = 5

    /// 把一个可编码的值编成控制消息（键序固定，便于比对和日志）。
    public static func control(encoding value: some Encodable) throws -> CallChannelMessage {
        let json = try HTTPTransport.makeEncoder().encode(value)
        guard isJSONObject(json) else { throw SealError.malformed("控制消息必须是 JSON 对象") }
        return .control(json)
    }

    /// 编成线路上的明文。控制消息内容不是 JSON 对象时抛 `SealError.malformed`。
    public func encoded() throws(SealError) -> Data {
        switch self {
        case .control(let json):
            guard isJSONObject(json) else { throw .malformed("控制消息必须是 JSON 对象") }
            var out = Data([Self.controlType])
            try SealedFrame.append(json, to: &out)
            return out
        case .audio(let seq, let payload):
            var out = Data(capacity: Self.audioHeaderLength + payload.count)
            out.append(Self.audioType)
            appendUInt32(seq, to: &out)
            out.append(payload)
            return out
        }
    }

    /// 解一条明文。类型不认识抛 `.unknownType`，长度不够抛 `.truncated`，控制内容不是 JSON 对象抛 `.malformed`。
    public init(decoding data: Data) throws(SealError) {
        guard let type = data.first else { throw .truncated }
        let s = data.startIndex
        switch type {
        case Self.controlType:
            let json = try SealedFrame.unpad(Data(data[(s + 1)...]))
            guard isJSONObject(json) else { throw .malformed("控制消息不是 JSON 对象") }
            self = .control(json)
        case Self.audioType:
            guard data.count >= Self.audioHeaderLength else { throw .truncated }
            self = .audio(seq: readUInt32(data, at: s + 1), payload: Data(data[(s + Self.audioHeaderLength)...]))
        default:
            throw .unknownType(type)
        }
    }
}
