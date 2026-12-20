import Foundation

// 通话界面直接观察的值类型。全部是快照，修改只能通过 `CallManager` 的操作。

/// 一通电话结束的原因。界面据此显示"通话结束"那一行字。
public enum CallEndReason: Hashable, Sendable {
    /// 通话中本机挂断。
    case localHangUp
    /// 去电在接通前被本机取消。
    case cancelled
    /// 通话中对方挂断。
    case remoteHangUp
    /// 来电被本机拒接。
    case declined
    /// 未接来电：对方在接通前挂了，或一直没接通。
    case missed
    /// 去电：对方忙。
    case remoteBusy
    /// 去电：无人接听或被对方拒绝。
    case noAnswer
    /// 来电已在别处接听或处理（服务端报告的结果不是本机造成的）。
    case answeredElsewhere
    /// 失败，附可读描述（不含号码等隐私）。
    case failed(String)

    /// 默认的界面文案。
    public var displayText: String { displayText(in: .current) }

    /// `.failed` 带的原因是出错那一刻按当时的语言生成的，这里只决定外面那层"呼叫失败"的语言。
    public func displayText(in language: AppLanguage) -> String {
        switch self {
        case .localHangUp: localized("通话结束", in: language)
        case .cancelled: localized("已取消", in: language)
        case .remoteHangUp: localized("对方已挂断", in: language)
        case .declined: localized("已拒接", in: language)
        case .missed: localized("未接来电", in: language)
        case .remoteBusy: localized("对方忙", in: language)
        case .noAnswer: localized("无人接听", in: language)
        case .answeredElsewhere: localized("已在别处处理", in: language)
        case .failed(let detail):
            detail.isEmpty ? localized("呼叫失败", in: language) : localized("呼叫失败：\(detail)", in: language)
        }
    }

    /// 是不是本机主动结束的。CallKit 适配器据此区分用 `CXEndCallAction` 还是 `reportCall(endedAt:)`。
    public var isLocallyInitiated: Bool {
        switch self {
        case .localHangUp, .cancelled, .declined: true
        default: false
        }
    }
}

/// 通话所处阶段。
public enum CallPhase: Hashable, Sendable {
    /// 来电振铃中，等用户接听或拒接。
    case incomingRinging
    /// 用户已点接听，正在接通（可能还在等 INVITE，也可能在等媒体）。
    case connecting
    /// 去电已发出，对方还没振铃。
    case dialing
    /// 去电对方振铃中。
    case remoteRinging
    /// 通话中。
    case active
    /// 已结束。session 会保留一小段时间供界面显示，然后清空。
    case ended(CallEndReason)

    public var isEnded: Bool {
        if case .ended = self { true } else { false }
    }

    /// 结束原因；未结束为 nil。
    public var endReason: CallEndReason? {
        if case .ended(let reason) = self { reason } else { nil }
    }

    /// 默认的界面文案。
    public var displayText: String { displayText(in: .current) }

    public func displayText(in language: AppLanguage) -> String {
        switch self {
        case .incomingRinging: localized("来电", in: language)
        case .connecting: localized("正在接通…", in: language)
        case .dialing: localized("正在呼叫…", in: language)
        case .remoteRinging: localized("对方振铃中", in: language)
        case .active: localized("通话中", in: language)
        case .ended(let reason): reason.displayText(in: language)
        }
    }
}

/// 当前通话的快照。
public struct CallSession: Identifiable, Hashable, Sendable {
    /// 通话 ID（小写 UUID 字符串），与 `CallRecord.id` 一致。
    public let id: String
    /// 对端号码。nil 表示还不知道（INVITE 先于来电通知到达，正在向网关补查）；
    /// 空串表示号码被隐藏。
    public var peer: PeerID?
    public let direction: CallRecord.Direction
    public var phase: CallPhase
    /// 来电为服务端记录的振铃开始时间，去电为发起时间。
    public let startedAt: Date
    /// 接通时间；没接通为 nil。
    public var connectedAt: Date?
    public var endedAt: Date?
    public var isMuted: Bool
    public var isSpeakerOn: Bool
    /// 本通电话里已按下的 DTMF 串，按顺序累积。
    public var dtmfDigits: String

    public init(
        id: String,
        peer: PeerID?,
        direction: CallRecord.Direction,
        phase: CallPhase,
        startedAt: Date,
        connectedAt: Date? = nil,
        endedAt: Date? = nil,
        isMuted: Bool = false,
        isSpeakerOn: Bool = false,
        dtmfDigits: String = ""
    ) {
        self.id = id
        self.peer = peer
        self.direction = direction
        self.phase = phase
        self.startedAt = startedAt
        self.connectedAt = connectedAt
        self.endedAt = endedAt
        self.isMuted = isMuted
        self.isSpeakerOn = isSpeakerOn
        self.dtmfDigits = dtmfDigits
    }

    public var isIncoming: Bool { direction == .incoming }
    /// 还没结束（包括振铃、接通中）。
    public var isLive: Bool { !phase.isEnded }

    /// 接通后的通话时长。没接通为 nil；已结束时按结束时间算，否则按 `now` 算。
    public func duration(at now: Date = Date()) -> TimeInterval? {
        guard let connectedAt else { return nil }
        return max(0, (endedAt ?? now).timeIntervalSince(connectedAt))
    }
}

/// `CallManager.startOutgoing(to:allowing:)` 在建立 session 之前就能判定的问题。
///
/// 靠规则推测或缓存状态得出的（`isOverridable`）只该提示，用户坚持时带上 `override` 再调一次；
/// 物理上做不到的（没有号码、模块正在通话）才是硬拦。
public enum CallStartError: Error, Hashable, Sendable {
    /// 紧急号码。经网关拨出不一定合适，界面说明后让用户选（可放行）。
    case emergencyNumber(EmergencyNumbers.Kind)
    /// 规则判断这个号码多半打不通（比如短信通道号），但它有号码可拨（可放行）。
    case likelyNotCallable
    /// 最近一次状态显示模块不在线（可放行：状态可能过时）。
    case modemOffline
    /// 最近一次状态显示模块没注册上 VoLTE（可放行：状态可能过时）。
    case volteUnavailable
    /// 没有可拨的号码（字母发件人、隐藏号码）。
    case noDialableNumber
    /// 已经有一通电话（模块同一时刻只能打一通）。
    case busy

    /// 放行这项检查要带的选项；硬拦的返回 nil。
    public var override: CallStartOverrides? {
        switch self {
        case .emergencyNumber: .emergencyNumber
        case .likelyNotCallable: .likelyNotCallable
        case .modemOffline: .modemOffline
        case .volteUnavailable: .volteUnavailable
        case .noDialableNumber, .busy: nil
        }
    }

    public var isOverridable: Bool { override != nil }
}

/// 用户已确认放行的去电检查。默认不放行任何一项。
public struct CallStartOverrides: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let emergencyNumber = CallStartOverrides(rawValue: 1 << 0)
    public static let likelyNotCallable = CallStartOverrides(rawValue: 1 << 1)
    public static let modemOffline = CallStartOverrides(rawValue: 1 << 2)
    public static let volteUnavailable = CallStartOverrides(rawValue: 1 << 3)
}

/// 由 app 注入的去电前置判断结果，通常来自最近一次的 `ModemStatus`。
public enum CallAvailability: Hashable, Sendable {
    case available
    case modemOffline
    case volteUnavailable

    /// 按模块状态判断。
    public init(_ status: ModemStatus) {
        if !status.online {
            self = .modemOffline
        } else if !status.imsRegistered {
            self = .volteUnavailable
        } else {
            self = .available
        }
    }
}

/// `CallManager.reportIncoming` 的处理结果。`VoIPPushCoordinator` 据此决定
/// 是否还要结束已经补报给 CallKit 的那通：只有 `PKVoIPPushMetadata.mustReport` 为 true 时才会补报（docs/api.md 5.1）。
public enum IncomingCallOutcome: Hashable, Sendable {
    /// 已向 `SystemCallUI` 报告并开始振铃（或报告后发现已结束并随即报告结束）。
    case reported
    /// 同一 callID 正在处理或已处理过，什么都没做。
    case duplicate
    /// 正在通话，已让服务端拒掉这通，当前通话不受影响。
    case rejectedBusy
    /// `SystemCallUI` 拒绝了这通（勿扰、屏蔽等），已让服务端拒掉。
    case rejectedBySystem
    /// 通知已过期，没有振铃。`mustReport` 为 true 时已向 `SystemCallUI` 报告并立刻报告结束，否则什么都没报告。
    case expired
}
