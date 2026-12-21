import Foundation

// 推送负载的解析（docs/api.md 第 5 节）。入参是系统给的 `[AnyHashable: Any]`，
// 这里只做取值和校验，不依赖 PushKit / UserNotifications。

/// VoIP 来电推送（5.1）：`{"v": 1, "type": "call", "call_id", "from", "ts"}`。
public struct VoIPCallPush: Hashable, Sendable {
    /// 小写 UUID 字符串。
    public let callID: String
    /// 来电号码；空串表示隐藏号码，或者网关发推送时还没拿到号码（`CallManager` 之后用通话事件里的号码补上）。
    public let peer: PeerID
    /// 服务端记录的振铃开始时间（Unix 毫秒）。
    public let startTimestamp: Int64

    public init(callID: String, peer: PeerID, startTimestamp: Int64) {
        self.callID = callID
        self.peer = peer
        self.startTimestamp = startTimestamp
    }

    public enum ParseResult: Hashable, Sendable {
        case call(VoIPCallPush)
        /// 不是能处理的来电推送。`callID` 是能认出来的合法 call_id（可能为 nil），
        /// 仍要向系统补报时用它，免得同一通在"最近通话"里出现两条。
        case malformed(callID: String?)
    }

    public static func parse(_ payload: [AnyHashable: Any]) -> ParseResult {
        let callID = (payload["call_id"] as? String).flatMap(canonicalCallID)
        guard payload["type"] as? String == "call", let callID,
              let ts = integer(payload["ts"]) else {
            return .malformed(callID: callID)
        }
        // 缺 from 按隐藏号码处理：号码只影响显示，不该因此丢掉一通来电。
        let peer = payload["from"] as? String ?? ""
        return .call(VoIPCallPush(callID: callID, peer: peer, startTimestamp: ts))
    }

    /// CallKit 的 UUID 直接用 call_id，所以必须是合法 UUID；统一成小写。
    public static func canonicalCallID(_ raw: String) -> String? {
        UUID(uuidString: raw).map { $0.uuidString.lowercased() }
    }

    static func integer(_ value: Any?) -> Int64? {
        switch value {
        // JSON 数字经系统解码后是 NSNumber；布尔也是 NSNumber，要排除。
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
            let double = number.doubleValue
            guard double.isFinite, double == double.rounded(), abs(double) < 9.0e15 else { return nil }
            return number.int64Value
        default:
            return nil
        }
    }
}

/// 普通远程通知的种类（5.2、5.3），决定用户点开后去哪个 tab。
public enum RemoteNotificationKind: Hashable, Sendable {
    case sms
    case missedCall
    case other

    public init(userInfo: [AnyHashable: Any]) {
        switch userInfo["type"] as? String {
        case "sms": self = .sms
        case "call_missed": self = .missedCall
        default: self = .other
        }
    }
}

/// 用户点开普通通知后去哪儿。
///
/// 通知服务扩展解密成功时会把 `peer` 写回 userInfo（短信），就能直接打开那个会话；
/// 未接来电的 `call_id` 在推送里本来就是明文。都没有时只切到对应的 tab。
public enum NotificationDestination: Hashable, Sendable {
    case thread(PeerID)
    case call(id: String)
    case tab(RemoteNotificationKind)

    public init(userInfo: [AnyHashable: Any]) {
        let kind = RemoteNotificationKind(userInfo: userInfo)
        switch kind {
        case .sms:
            // 空串是合法的会话键（隐藏号码会话）。
            if let peer = userInfo["peer"] as? String {
                self = .thread(peer)
            } else {
                self = .tab(kind)
            }
        case .missedCall:
            if let id = (userInfo["call_id"] as? String).flatMap(VoIPCallPush.canonicalCallID) {
                self = .call(id: id)
            } else {
                self = .tab(kind)
            }
        case .other:
            self = .tab(kind)
        }
    }
}

extension DeviceInfo {
    /// 推送 token 的上报格式：十六进制小写（2.3）。
    public static func hexToken(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }
}

extension DeviceInfo.PushEnvironment {
    /// 由 entitlements 里 `aps-environment` 的取值换算；认不出时为 nil，不上报这个字段。
    public init?(apsEnvironment: String) {
        switch apsEnvironment.trimmingCharacters(in: .whitespaces).lowercased() {
        case "development": self = .sandbox
        case "production": self = .production
        default: return nil
        }
    }
}
