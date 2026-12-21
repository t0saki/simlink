import Foundation

// 只在解码线上 JSON 时用到的中间类型，不对外暴露。

/// `/v1/sync` 的响应。`next` 规定是字符串，但也容忍数字，免得服务端实现手滑导致整页失败。
struct WireSyncPage: Decodable {
    var events: [WireEvent]
    var next: String
    var hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case events, next
        case hasMore = "has_more"
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        events = try c.decode([WireEvent].self, forKey: .events)
        if let s = try? c.decode(String.self, forKey: .next) {
            next = s
        } else {
            next = String(try c.decode(Int64.self, forKey: .next))
        }
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
    }

    var page: SyncPage {
        SyncPage(events: events.map(\.sequenced), next: next, hasMore: hasMore)
    }
}

/// `{"seq":1,"type":"message.upsert","data":{…}}`。
/// `seq` 缺失或类型不对整页失败（游标没法前进）；`data` 解不出来只把这一条降级为 `.unknown`。
struct WireEvent: Decodable {
    var seq: Int64
    var event: SyncEvent

    var sequenced: SequencedEvent { SequencedEvent(seq: seq, event: event) }

    enum CodingKeys: String, CodingKey {
        case seq, type, data
    }

    /// `thread.read` 和 `thread.delete` 共用：`{"peer","up_to_ts"}`。
    struct PeerUpTo: Decodable {
        var peer: String
        var upToTs: Int64
        enum CodingKeys: String, CodingKey {
            case peer
            case upToTs = "up_to_ts"
        }
    }

    struct IDOnly: Decodable { var id: String }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let seq = try c.decode(Int64.self, forKey: .seq)
        self.seq = seq
        let type = try c.decode(String.self, forKey: .type)
        do {
            switch type {
            case "message.upsert":
                event = .messageUpsert(try c.decode(Message.self, forKey: .data))
            case "message.delete":
                event = .messageDelete(id: try c.decode(IDOnly.self, forKey: .data).id)
            case "thread.read":
                let d = try c.decode(PeerUpTo.self, forKey: .data)
                event = .threadRead(peer: d.peer, upToTimestamp: d.upToTs)
            case "thread.delete":
                // 缺 up_to_ts 的（旧格式）解不出来，按 unknown 跳过：宁可少删，不能误删新消息。
                let d = try c.decode(PeerUpTo.self, forKey: .data)
                event = .threadDelete(peer: d.peer, upToTimestamp: d.upToTs)
            case "call.upsert":
                event = .callUpsert(try c.decode(CallRecord.self, forKey: .data))
            default:
                event = .unknown(type: type)
            }
        } catch {
            Log.gateway.error("同步事件 #\(seq) \(type, privacy: .public) 解码失败，按 unknown 跳过：\(HTTPTransport.describe(decodingError: error), privacy: .public)")
            event = .unknown(type: type)
        }
    }
}

/// `POST /v1/calls/{id}/ready` 的响应。
struct WireCallReady: Decodable {
    var state: String
    var result: String?

    var response: CallReadyResponse {
        switch state {
        case "ringing":
            return .ringing
        case "ended":
            // 另一台设备接了时网关回 `answered_elsewhere`（通道消息里的取值，api.md 6.1 要点 7），
            // 通话记录里那是 `answered`；按记录的说法交给 `CallManager`，它对没接通的来电翻成"已在别处处理"。
            guard let result else { return .ended(nil) }
            if result == "answered_elsewhere" { return .ended(.answered) }
            return .ended(CallRecord.Result(rawValue: result) ?? .failed)
        default:
            // 持有这通的设备接听之后网关回 `active`；以后的网关可能还有别的阶段。只要不是 ended，这通就还在，
            // 不能当成解码失败（那会让 app 把正在通话的电话按失败结束）。
            return .inProgress
        }
    }
}

/// `POST /v1/pair` 的响应。
struct WirePairResponse: Decodable {
    var deviceID: String
    var token: String
    var pushKey: String

    enum CodingKeys: String, CodingKey {
        case token
        case deviceID = "device_id"
        case pushKey = "push_key"
    }
}

struct WireSendMessage: Encodable {
    var to: String
    var body: String
    var clientID: String

    enum CodingKeys: String, CodingKey {
        case to, body
        case clientID = "client_id"
    }
}

struct WireThreadRead: Encodable {
    var peer: String
    var upToTs: Int64

    enum CodingKeys: String, CodingKey {
        case peer
        case upToTs = "up_to_ts"
    }
}

struct WireUpTo: Encodable {
    var upToTs: Int64

    enum CodingKeys: String, CodingKey {
        case upToTs = "up_to_ts"
    }
}

struct WireDial: Encodable {
    var to: String
    var callID: String

    enum CodingKeys: String, CodingKey {
        case to
        case callID = "call_id"
    }
}

struct WireDTMF: Encodable {
    var digits: String
}

struct WirePairRequest: Encodable {
    var code: String
    var deviceName: String

    enum CodingKeys: String, CodingKey {
        case code
        case deviceName = "device_name"
    }
}
