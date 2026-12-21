import Foundation

// 网关数据模型。字段名与线上 JSON（snake_case）的对应关系写在各自的 CodingKeys 里。
// 时间一律是 Unix 毫秒（Int64），用 `Date(millisecondsSince1970:)` 转换。

/// 会话对端的标识：服务端规范化后的号码或发件人串（`+8613800138000`、`95588`、`Apple`）。
/// app 把它当作不透明的会话键，只在显示时做格式化（见 `Peer`）。空串表示号码被隐藏。
public typealias PeerID = String

public extension Date {
    init(millisecondsSince1970 ms: Int64) {
        self.init(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    var millisecondsSince1970: Int64 {
        Int64((timeIntervalSince1970 * 1000).rounded())
    }
}

// MARK: - 短信

public struct Message: Codable, Hashable, Identifiable, Sendable {
    public enum Direction: String, Codable, Sendable {
        case incoming = "in"
        case outgoing = "out"
    }

    public enum Status: String, Codable, Sendable {
        /// 已被服务端接受，等待模块发送。本地乐观插入的消息也用这个状态。
        case queued
        case sending
        case sent
        /// 收到了送达回执（不一定有）。
        case delivered
        case failed
        /// 收到的短信。
        case received

        /// 未知取值按 `sent`（发出方向）处理，保证旧客户端遇到新状态不崩。
        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Status(rawValue: raw) ?? .sent
        }
    }

    public var id: String
    public var peer: PeerID
    public var direction: Direction
    public var body: String
    public var timestamp: Int64
    public var status: Status
    /// 发送失败时服务端给出的可读原因。
    public var error: String?
    public var isRead: Bool
    /// 发送时客户端生成的幂等键；收到的短信为 nil。
    public var clientID: String?

    public init(
        id: String,
        peer: PeerID,
        direction: Direction,
        body: String,
        timestamp: Int64,
        status: Status,
        error: String? = nil,
        isRead: Bool = true,
        clientID: String? = nil
    ) {
        self.id = id
        self.peer = peer
        self.direction = direction
        self.body = body
        self.timestamp = timestamp
        self.status = status
        self.error = error
        self.isRead = isRead
        self.clientID = clientID
    }

    enum CodingKeys: String, CodingKey {
        case id, peer, direction, body, status, error
        case timestamp = "ts"
        case isRead = "read"
        case clientID = "client_id"
    }

    public var date: Date { Date(millisecondsSince1970: timestamp) }
    public var isIncoming: Bool { direction == .incoming }
}

/// 会话列表里的一行，由本地库从消息聚合得到。
public struct ThreadSummary: Hashable, Identifiable, Sendable {
    public var peer: PeerID
    public var lastMessage: Message
    public var unreadCount: Int
    /// 输入到一半还没发出的草稿。
    public var draft: String?

    public var id: PeerID { peer }

    public init(peer: PeerID, lastMessage: Message, unreadCount: Int, draft: String? = nil) {
        self.peer = peer
        self.lastMessage = lastMessage
        self.unreadCount = unreadCount
        self.draft = draft
    }
}

// MARK: - 通话

public struct CallRecord: Codable, Hashable, Identifiable, Sendable {
    public enum Direction: String, Codable, Sendable {
        case incoming = "in"
        case outgoing = "out"
    }

    public enum Result: String, Codable, Sendable {
        case answered
        case missed
        case rejected
        /// 去电在对方接听前被主叫挂断。
        case cancelled
        case busy
        case failed

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Result(rawValue: raw) ?? .failed
        }
    }

    /// 通话 ID（小写 UUID 字符串）。来电由服务端生成；去电由 app 生成并随 INVITE 带给服务端。
    public var id: String
    public var peer: PeerID
    public var direction: Direction
    public var startTimestamp: Int64
    public var answerTimestamp: Int64?
    public var endTimestamp: Int64?
    /// nil 表示通话还在进行（振铃或通话中）。
    public var result: Result?
    /// 未接来电是否已被用户看过（用于角标）。
    public var isSeen: Bool

    public init(
        id: String,
        peer: PeerID,
        direction: Direction,
        startTimestamp: Int64,
        answerTimestamp: Int64? = nil,
        endTimestamp: Int64? = nil,
        result: Result? = nil,
        isSeen: Bool = true
    ) {
        self.id = id
        self.peer = peer
        self.direction = direction
        self.startTimestamp = startTimestamp
        self.answerTimestamp = answerTimestamp
        self.endTimestamp = endTimestamp
        self.result = result
        self.isSeen = isSeen
    }

    enum CodingKeys: String, CodingKey {
        case id, peer, direction, result
        case startTimestamp = "start_ts"
        case answerTimestamp = "answer_ts"
        case endTimestamp = "end_ts"
        case isSeen = "seen"
    }

    public var startDate: Date { Date(millisecondsSince1970: startTimestamp) }
    public var isLive: Bool { result == nil }
    public var isMissed: Bool { direction == .incoming && result == .missed }

    /// 接通后的通话时长；没接通为 nil。
    public var duration: TimeInterval? {
        guard let answerTimestamp, let endTimestamp, endTimestamp >= answerTimestamp else { return nil }
        return TimeInterval(endTimestamp - answerTimestamp) / 1000
    }
}

// MARK: - 同步

/// `/v1/sync` 变更流里的一条事件。
public enum SyncEvent: Hashable, Sendable {
    case messageUpsert(Message)
    case messageDelete(id: String)
    case threadRead(peer: PeerID, upToTimestamp: Int64)
    /// 删除该会话里 `ts ≤ upToTimestamp` 的消息；之后的新消息不受影响。
    case threadDelete(peer: PeerID, upToTimestamp: Int64)
    case callUpsert(CallRecord)
    /// 这个版本不认识的事件类型：跳过，但游标照常前进。
    case unknown(type: String)
}

public struct SequencedEvent: Hashable, Sendable {
    public var seq: Int64
    public var event: SyncEvent

    public init(seq: Int64, event: SyncEvent) {
        self.seq = seq
        self.event = event
    }
}

public struct SyncPage: Hashable, Sendable {
    public var events: [SequencedEvent]
    /// 下一次请求要带的游标。对 app 是不透明字符串；初始值为 `SyncPage.initialCursor`。
    public var next: String
    public var hasMore: Bool

    public static let initialCursor = "0"

    public init(events: [SequencedEvent], next: String, hasMore: Bool) {
        self.events = events
        self.next = next
        self.hasMore = hasMore
    }
}

// MARK: - 配置与状态

public struct GatewayConfig: Codable, Hashable, Sendable {
    /// 都可能为 nil：很多 SIM 卡没写入本机号码（AT+CNUM 为空），模块离线时运营商也读不到。
    public struct SIM: Codable, Hashable, Sendable {
        public var number: String?
        public var operatorName: String?

        enum CodingKeys: String, CodingKey {
            case number
            case operatorName = "operator"
        }

        public init(number: String? = nil, operatorName: String? = nil) {
            self.number = number
            self.operatorName = operatorName
        }
    }

    public struct SIP: Codable, Hashable, Sendable {
        public var host: String
        public var port: Int
        public var transport: String
        public var domain: String
        public var username: String
        public var password: String
        public var srtp: String
        public var codecs: [String]
        public var registerExpires: Int

        enum CodingKeys: String, CodingKey {
            case host, port, transport, domain, username, password, srtp, codecs
            case registerExpires = "register_expires"
        }

        public init(
            host: String, port: Int, transport: String, domain: String, username: String,
            password: String, srtp: String, codecs: [String], registerExpires: Int
        ) {
            self.host = host
            self.port = port
            self.transport = transport
            self.domain = domain
            self.username = username
            self.password = password
            self.srtp = srtp
            self.codecs = codecs
            self.registerExpires = registerExpires
        }
    }

    public struct Limits: Codable, Hashable, Sendable {
        public var smsMaxChars: Int

        enum CodingKeys: String, CodingKey {
            case smsMaxChars = "sms_max_chars"
        }

        /// 服务端没给时用的上限，与 mock 和 `MessageService` 的默认值一致。
        public static let defaultSMSMaxChars = 1000

        public init(smsMaxChars: Int = Limits.defaultSMSMaxChars) {
            self.smsMaxChars = smsMaxChars
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            smsMaxChars = try c.decodeIfPresent(Int.self, forKey: .smsMaxChars) ?? Self.defaultSMSMaxChars
        }
    }

    public struct Features: Codable, Hashable, Sendable {
        public var stream: Bool
        public var deliveryReport: Bool

        enum CodingKeys: String, CodingKey {
            case stream
            case deliveryReport = "delivery_report"
        }

        public init(stream: Bool = false, deliveryReport: Bool = false) {
            self.stream = stream
            self.deliveryReport = deliveryReport
        }

        /// 缺省或 null 一律当作不支持。
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            stream = try c.decodeIfPresent(Bool.self, forKey: .stream) ?? false
            deliveryReport = try c.decodeIfPresent(Bool.self, forKey: .deliveryReport) ?? false
        }
    }

    /// 通话通道的音频参数（docs/api.md 2.5、transport.md 6.5）。实际用的编码和帧长以通道 `state` 消息为准。
    public struct Media: Codable, Hashable, Sendable {
        public var codecs: [String]
        /// 每帧毫秒数。
        public var ptime: Int

        public static let defaultCodecs = ["pcmu"]
        public static let defaultPtime = 20

        public init(codecs: [String] = Media.defaultCodecs, ptime: Int = Media.defaultPtime) {
            self.codecs = codecs
            self.ptime = ptime
        }

        /// 字段缺省或为 null 时按 `["pcmu"]`、20。
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            codecs = try c.decodeIfPresent([String].self, forKey: .codecs) ?? Self.defaultCodecs
            ptime = try c.decodeIfPresent(Int.self, forKey: .ptime) ?? Self.defaultPtime
        }
    }

    public var sim: SIM
    /// 旧版（SIP）网关和 mock 才有；新网关不再发（transport.md 6.5），为 nil。
    public var sip: SIP?
    /// 新网关的通话通道参数；旧版网关、mock 没有这一块时为 nil。
    public var media: Media?
    public var limits: Limits
    public var features: Features

    public init(sim: SIM, sip: SIP? = nil, media: Media? = nil, limits: Limits, features: Features) {
        self.sim = sim
        self.sip = sip
        self.media = media
        self.limits = limits
        self.features = features
    }

    enum CodingKeys: String, CodingKey {
        case sim, sip, media, limits, features
    }

    /// 每一块都可以缺省或为 null：缺省时用默认值（`sip`、`media` 为 nil），
    /// 不让一个读不到的字段拖垮整份配置（docs/api.md 2.5）。
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sim = try c.decodeIfPresent(SIM.self, forKey: .sim) ?? SIM()
        sip = try c.decodeIfPresent(SIP.self, forKey: .sip)
        media = try c.decodeIfPresent(Media.self, forKey: .media)
        limits = try c.decodeIfPresent(Limits.self, forKey: .limits) ?? Limits()
        features = try c.decodeIfPresent(Features.self, forKey: .features) ?? Features()
    }

    /// 缓存时省掉为 nil 的块，和服务端的形状一致。
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sim, forKey: .sim)
        try c.encodeIfPresent(sip, forKey: .sip)
        try c.encodeIfPresent(media, forKey: .media)
        try c.encode(limits, forKey: .limits)
        try c.encode(features, forKey: .features)
    }
}

public struct ModemStatus: Codable, Hashable, Sendable {
    public var online: Bool
    public var operatorName: String?
    /// 接入制式，如 `LTE`。
    public var rat: String?
    /// 0…5 格。
    public var signalBars: Int?
    /// VoLTE（IMS）是否注册成功。没注册时打不了电话。
    public var imsRegistered: Bool
    public var inCall: Bool

    enum CodingKeys: String, CodingKey {
        case online, rat
        case operatorName = "operator"
        case signalBars = "signal_bars"
        case imsRegistered = "ims_registered"
        case inCall = "in_call"
    }

    public init(
        online: Bool, operatorName: String? = nil, rat: String? = nil, signalBars: Int? = nil,
        imsRegistered: Bool = false, inCall: Bool = false
    ) {
        self.online = online
        self.operatorName = operatorName
        self.rat = rat
        self.signalBars = signalBars
        self.imsRegistered = imsRegistered
        self.inCall = inCall
    }

    /// 模块读不到的字段可能缺省或为 null（docs/api.md 2.6）。VoLTE、通话状态读不到时按"没有"处理：
    /// 宁可显示打不了电话，也不要误以为能打。
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        online = try c.decode(Bool.self, forKey: .online)
        operatorName = try c.decodeIfPresent(String.self, forKey: .operatorName)
        rat = try c.decodeIfPresent(String.self, forKey: .rat)
        signalBars = try c.decodeIfPresent(Int.self, forKey: .signalBars)
        imsRegistered = try c.decodeIfPresent(Bool.self, forKey: .imsRegistered) ?? false
        inCall = try c.decodeIfPresent(Bool.self, forKey: .inCall) ?? false
    }
}

public struct GatewayStatus: Codable, Hashable, Sendable {
    public struct SMSStorage: Codable, Hashable, Sendable {
        public var used: Int
        public var total: Int

        public init(used: Int, total: Int) {
            self.used = used
            self.total = total
        }
    }

    public var modem: ModemStatus
    public var smsStorage: SMSStorage?
    public var serverTimestamp: Int64
    public var version: String

    enum CodingKeys: String, CodingKey {
        case modem, version
        case smsStorage = "sms_storage"
        case serverTimestamp = "server_ts"
    }

    public init(modem: ModemStatus, smsStorage: SMSStorage? = nil, serverTimestamp: Int64, version: String) {
        self.modem = modem
        self.smsStorage = smsStorage
        self.serverTimestamp = serverTimestamp
        self.version = version
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modem = try c.decode(ModemStatus.self, forKey: .modem)
        // 存储计数读不全（used/total 为 null）时整块当作未知，而不是让整个状态解析失败。
        smsStorage = (try? c.decodeIfPresent(SMSStorage.self, forKey: .smsStorage)) ?? nil
        serverTimestamp = try c.decode(Int64.self, forKey: .serverTimestamp)
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
    }
}

// MARK: - 设备与凭据

/// 配对后拿到的全部凭据。整体存进 Keychain。
///
/// 两把 Noise 密钥都没有是明文模式（和以前完全一样）；都有是密封模式（docs/transport.md 第 4、7 节），
/// 这时 `baseURL` 是 edge 上的根地址，请求、事件流透明地走 Noise。
/// 旧版本存下的凭据没有这两个字段，照样能解出来（就是明文模式）。
public struct Credentials: Codable, Hashable, Sendable {
    /// 网关小服务的根地址，如 `https://gw.example.com:8443`。来自配对链接，不写死。
    /// 密封模式下是 edge 上的 `https://<host>/a/<phone-secret>`。
    public var baseURL: URL
    public var deviceID: String
    public var token: String
    /// 推送正文加密用的对称密钥（base64，32 字节）。
    public var pushKey: String
    /// home 的 Noise 静态公钥（32 字节，来自配对链接的 `k`）。明文模式为 nil。
    public var homePublicKey: Data?
    /// 本设备的 Noise 静态私钥（32 字节，配对前生成）。它就是密封模式下的设备身份，绝不能进日志。
    public var devicePrivateKey: Data?

    public init(
        baseURL: URL, deviceID: String, token: String, pushKey: String,
        homePublicKey: Data? = nil, devicePrivateKey: Data? = nil
    ) {
        self.baseURL = baseURL
        self.deviceID = deviceID
        self.token = token
        self.pushKey = pushKey
        self.homePublicKey = homePublicKey
        self.devicePrivateKey = devicePrivateKey
    }
}

/// `PUT /v1/device` 上报的设备信息。字段都可选，只发有值的。
public struct DeviceInfo: Codable, Hashable, Sendable {
    public enum PushEnvironment: String, Codable, Sendable {
        case sandbox
        case production
    }

    public var name: String?
    public var apnsToken: String?
    public var voipToken: String?
    public var pushEnvironment: PushEnvironment?
    public var bundleID: String?
    public var appVersion: String?
    public var osVersion: String?
    public var locale: String?

    enum CodingKeys: String, CodingKey {
        case name, locale
        case apnsToken = "apns_token"
        case voipToken = "voip_token"
        case pushEnvironment = "push_env"
        case bundleID = "bundle_id"
        case appVersion = "app_version"
        case osVersion = "os_version"
    }

    public init(
        name: String? = nil, apnsToken: String? = nil, voipToken: String? = nil,
        pushEnvironment: PushEnvironment? = nil, bundleID: String? = nil,
        appVersion: String? = nil, osVersion: String? = nil, locale: String? = nil
    ) {
        self.name = name
        self.apnsToken = apnsToken
        self.voipToken = voipToken
        self.pushEnvironment = pushEnvironment
        self.bundleID = bundleID
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.locale = locale
    }
}
