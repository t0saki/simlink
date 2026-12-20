import Foundation
import Testing
@testable import SimlinkCore

@Suite("推送负载")
struct PushPayloadTests {
    static let callID = "C26EAEE3-2404-4C2C-BE39-A44BC0F511A8"

    /// 和系统交给 PushKit 的一样：JSON 经 Foundation 解码成字典。
    func payload(_ json: String) throws -> [AnyHashable: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [AnyHashable: Any])
    }

    @Test("docs/api.md 5.1 的样例：call_id 统一成小写")
    func voipSample() throws {
        let p = try payload(#"{"v":1,"type":"call","call_id":"\#(Self.callID)","from":"+8613800138000","ts":1797741308023}"#)
        #expect(VoIPCallPush.parse(p) == .call(VoIPCallPush(
            callID: Self.callID.lowercased(), peer: "+8613800138000", startTimestamp: 1797741308023)))
    }

    @Test("缺 from 按隐藏号码处理")
    func missingFromIsHidden() throws {
        let p = try payload(#"{"type":"call","call_id":"\#(Self.callID)","ts":1}"#)
        #expect(VoIPCallPush.parse(p) == .call(VoIPCallPush(callID: Self.callID.lowercased(), peer: "", startTimestamp: 1)))
    }

    @Test("坏负载：认得出的 call_id 仍然带出来")
    func malformedKeepsCallID() throws {
        let id = Self.callID.lowercased()
        #expect(VoIPCallPush.parse(try payload(#"{"type":"sms","call_id":"\#(id)","ts":1}"#)) == .malformed(callID: id))
        #expect(VoIPCallPush.parse(try payload(#"{"type":"call","call_id":"\#(id)"}"#)) == .malformed(callID: id))
        #expect(VoIPCallPush.parse(try payload(#"{"type":"call","call_id":"\#(id)","ts":"1"}"#)) == .malformed(callID: id))
        #expect(VoIPCallPush.parse(try payload(#"{"type":"call","call_id":"\#(id)","ts":true}"#)) == .malformed(callID: id))
        #expect(VoIPCallPush.parse(try payload(#"{"type":"call","call_id":"\#(id)","ts":1.5}"#)) == .malformed(callID: id))
    }

    @Test("坏负载：call_id 不是 UUID 或缺失")
    func malformedWithoutCallID() throws {
        #expect(VoIPCallPush.parse(try payload(#"{"type":"call","call_id":"in-1","ts":1}"#)) == .malformed(callID: nil))
        #expect(VoIPCallPush.parse(try payload(#"{"type":"call","ts":1}"#)) == .malformed(callID: nil))
        #expect(VoIPCallPush.parse([:]) == .malformed(callID: nil))
        #expect(VoIPCallPush.parse(["call_id": 42, "type": "call", "ts": 1]) == .malformed(callID: nil))
    }

    @Test("普通通知的种类")
    func notificationKind() {
        #expect(RemoteNotificationKind(userInfo: ["type": "sms"]) == .sms)
        #expect(RemoteNotificationKind(userInfo: ["type": "call_missed"]) == .missedCall)
        #expect(RemoteNotificationKind(userInfo: ["type": "sync"]) == .other)
        #expect(RemoteNotificationKind(userInfo: [:]) == .other)
    }

    @Test("token 是十六进制小写")
    func hexToken() {
        #expect(DeviceInfo.hexToken(Data([0x00, 0x0f, 0xab, 0xff])) == "000fabff")
        #expect(DeviceInfo.hexToken(Data()) == "")
    }

    @Test("aps-environment 换算成 push_env")
    func pushEnvironment() {
        #expect(DeviceInfo.PushEnvironment(apsEnvironment: "development") == .sandbox)
        #expect(DeviceInfo.PushEnvironment(apsEnvironment: "production") == .production)
        #expect(DeviceInfo.PushEnvironment(apsEnvironment: "") == nil)
        #expect(DeviceInfo.PushEnvironment(apsEnvironment: "staging") == nil)
    }

    @Test("只带推送字段的上报：没带的字段不出现在 JSON 里，服务端按字段合并")
    func pushOnlyDeviceInfoEncoding() throws {
        let info = DeviceInfo(voipToken: "ab", pushEnvironment: .sandbox, bundleID: "app.simlink")
        let obj = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(info)) as? [String: Any])
        #expect(Set(obj.keys) == ["voip_token", "push_env", "bundle_id"])
        #expect(obj["push_env"] as? String == "sandbox")
    }
}
