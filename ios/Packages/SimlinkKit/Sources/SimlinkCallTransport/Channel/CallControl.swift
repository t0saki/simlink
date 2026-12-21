import Foundation
import SimlinkCore

/// 通话通道的控制消息（docs/transport.md 6.2）。
///
/// app → home 的消息用 `CallChannelMessage.control(encoding:)` 编码（键序固定）；
/// home → app 的消息只解出用得到的字段，多出来的字段忽略（以后加字段不影响老版本）。
enum CallControl {
    /// 现在双方都只支持 `pcmu`（6.3）。
    static let codecs = ["pcmu"]

    struct Attach: Encodable {
        let t = "attach"
        let callID: String
        let codecs = CallControl.codecs

        enum CodingKeys: String, CodingKey {
            case t
            case callID = "call_id"
            case codecs
        }
    }

    struct Dial: Encodable {
        let t = "dial"
        let callID: String
        let to: String
        let codecs = CallControl.codecs

        enum CodingKeys: String, CodingKey {
            case t
            case callID = "call_id"
            case to, codecs
        }
    }

    struct Answer: Encodable {
        let t = "answer"
    }

    struct Hangup: Encodable {
        let t = "hangup"
        /// `normal`、`decline`、`busy`、`failed`。
        let reason: String
    }

    struct DTMF: Encodable {
        let t = "dtmf"
        let digits: String
    }

    struct Ping: Encodable {
        let t = "ping"
        let n: UInt64
    }

    /// home → app 的一条控制消息。
    struct Incoming: Decodable, Equatable {
        /// `state`、`error`、`pong`。
        let t: String
        let callID: String?
        let state: String?
        let codec: String?
        let ptime: Int?
        let result: String?
        let cause: String?
        let code: String?
        let n: UInt64?

        enum CodingKeys: String, CodingKey {
            case t
            case callID = "call_id"
            case state, codec, ptime, result, cause, code, n
        }

        /// 解码失败（不是 JSON、缺 `t`）返回 nil：当作不认识的消息忽略，不断开。
        static func decode(_ json: Data) -> Incoming? {
            try? JSONDecoder().decode(Incoming.self, from: json)
        }
    }

    static func message(_ value: some Encodable) throws -> CallChannelMessage {
        try CallChannelMessage.control(encoding: value)
    }
}

/// `state` 消息里的通话状态。
enum CallChannelState: String, Sendable {
    /// 来电在振铃。
    case ringing
    /// 去电已拨出。
    case dialing
    /// 对方在振铃。
    case alerting
    /// 已接通。
    case active
    case ended
}
