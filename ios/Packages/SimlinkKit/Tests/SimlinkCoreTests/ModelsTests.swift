import Foundation
import Testing
@testable import SimlinkCore

/// 用 mock 实际返回的 JSON 做样本：解码 → 编码 → 再解码，必须相等；编码出来的字段名必须是线上的 snake_case。
@Suite("Models JSON")
struct ModelsTests {
    func roundTrip<T: Codable & Equatable>(_ type: T.Type, _ json: String) throws -> (T, [String: Any]) {
        let decoded = try JSONDecoder().decode(T.self, from: Data(json.utf8))
        let encoded = try JSONEncoder().encode(decoded)
        let again = try JSONDecoder().decode(T.self, from: encoded)
        #expect(again == decoded)
        let obj = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        return (decoded, obj)
    }

    @Test func message() throws {
        let (m, wire) = try roundTrip(Message.self, Fixtures.sentMessage)
        #expect(m.clientID == "c-1")
        #expect(m.status == .queued)
        #expect(m.date == Date(timeIntervalSince1970: 1797741307.982))
        #expect(Set(wire.keys).isSuperset(of: ["id", "peer", "direction", "body", "ts", "status", "read", "client_id"]))
    }

    @Test func messageUnknownStatusFallsBackToSent() throws {
        let json = #"{"id":"m","peer":"1","direction":"out","body":"x","ts":1,"status":"teleported","error":null,"read":true,"client_id":null}"#
        let m = try JSONDecoder().decode(Message.self, from: Data(json.utf8))
        #expect(m.status == .sent)
    }

    @Test func liveCall() throws {
        let (c, wire) = try roundTrip(CallRecord.self, Fixtures.liveCall)
        #expect(c.isLive)
        #expect(c.duration == nil)
        #expect(c.direction == .outgoing)
        #expect(Set(wire.keys).isSuperset(of: ["id", "peer", "direction", "start_ts", "seen"]))
    }

    @Test func endedCall() throws {
        let (c, wire) = try roundTrip(CallRecord.self, Fixtures.endedCall)
        #expect(c.result == .answered)
        #expect(!c.isMissed)
        #expect(wire["answer_ts"] as? Int64 == 1797741309099)
    }

    @Test func callUnknownResultFallsBackToFailed() throws {
        let json = #"{"id":"c","peer":"","direction":"in","start_ts":1,"answer_ts":null,"end_ts":2,"result":"weird","seen":true}"#
        let c = try JSONDecoder().decode(CallRecord.self, from: Data(json.utf8))
        #expect(c.result == .failed)
    }

    @Test func config() throws {
        let (cfg, wire) = try roundTrip(GatewayConfig.self, Fixtures.config)
        #expect(cfg.sip?.transport == "tls")
        #expect((wire["sip"] as? [String: Any])?["register_expires"] as? Int == 120)
        #expect((wire["sim"] as? [String: Any])?["operator"] as? String == "示例移动")
    }

    @Test func status() throws {
        let (s, wire) = try roundTrip(GatewayStatus.self, Fixtures.status)
        #expect(s.modem.imsRegistered)
        #expect((wire["modem"] as? [String: Any])?["signal_bars"] as? Int == 4)
        #expect(wire["server_ts"] != nil)
    }

    @Test func statusWithMinimalModem() throws {
        let json = #"{"modem": {"online": false, "ims_registered": false, "in_call": false}, "server_ts": 1, "version": "x"}"#
        let s = try JSONDecoder().decode(GatewayStatus.self, from: Data(json.utf8))
        #expect(s.modem == ModemStatus(online: false))
        #expect(s.smsStorage == nil)
    }

    /// 模块读不到的字段（本机号码、运营商、制式、信号、存储计数）为 null 或缺省时不能让整份解析失败。
    @Test func configWithUnreadableSIMFields() throws {
        let json = #"""
        {"sim": {"number": null, "operator": null},
         "sip": {"host": "h", "port": 1, "transport": "tls", "domain": "d", "username": "u", "password": "p",
                 "srtp": "sdes", "codecs": ["opus"], "register_expires": 120},
         "limits": {"sms_max_chars": null}, "features": {"stream": null}}
        """#
        let cfg = try JSONDecoder().decode(GatewayConfig.self, from: Data(json.utf8))
        #expect(cfg.sim == .init(number: nil, operatorName: nil))
        #expect(cfg.limits.smsMaxChars == GatewayConfig.Limits.defaultSMSMaxChars)
        #expect(cfg.features == .init(stream: false, deliveryReport: false))
        // 缓存再读回来也一样。
        #expect(try JSONDecoder().decode(GatewayConfig.self, from: JSONEncoder().encode(cfg)) == cfg)
    }

    @Test func configWithMissingOptionalBlocks() throws {
        let json = #"""
        {"sip": {"host": "h", "port": 1, "transport": "tls", "domain": "d", "username": "u", "password": "p",
                 "srtp": "sdes", "codecs": [], "register_expires": 120}}
        """#
        let cfg = try JSONDecoder().decode(GatewayConfig.self, from: Data(json.utf8))
        #expect(cfg.sim.number == nil)
        #expect(cfg.limits.smsMaxChars == 1000)
        #expect(!cfg.features.stream)
    }

    /// 新网关：没有 `sip`，有 `media`（docs/api.md 2.5、transport.md 6.5）。
    @Test func configWithoutSIPHasMedia() throws {
        let json = #"""
        {"sim": {"number": null, "operator": null}, "media": {"codecs": ["pcmu"], "ptime": 20},
         "limits": {"sms_max_chars": 1000}, "features": {"stream": true, "delivery_report": false}}
        """#
        let cfg = try JSONDecoder().decode(GatewayConfig.self, from: Data(json.utf8))
        #expect(cfg.sip == nil)
        #expect(cfg.media == .init(codecs: ["pcmu"], ptime: 20))
        #expect(cfg.features.stream)
        // 缓存再读回来也一样，而且不会凭空多出 `sip` 块。
        let encoded = try JSONEncoder().encode(cfg)
        #expect(try JSONDecoder().decode(GatewayConfig.self, from: encoded) == cfg)
        let wire = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(wire["sip"] == nil)
        #expect((wire["media"] as? [String: Any])?["ptime"] as? Int == 20)
    }

    @Test func configMediaFieldsDefault() throws {
        let json = #"{"media": {"codecs": null}}"#
        let cfg = try JSONDecoder().decode(GatewayConfig.self, from: Data(json.utf8))
        #expect(cfg.media == .init(codecs: ["pcmu"], ptime: 20))
        #expect(cfg.sip == nil)
        #expect(cfg.limits.smsMaxChars == 1000)
    }

    /// 旧版 mock 仍然发 `sip`、没有 `media`。
    @Test func mockConfigKeepsSIPWithoutMedia() throws {
        let cfg = try JSONDecoder().decode(GatewayConfig.self, from: Data(Fixtures.config.utf8))
        #expect(cfg.media == nil)
        #expect(cfg.sip?.port == 12840)
        let wire = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(cfg)) as? [String: Any]
        )
        #expect(wire["media"] == nil)
    }

    @Test func statusWithUnreadableModemFields() throws {
        let json = #"""
        {"modem": {"online": true, "operator": null, "rat": null, "signal_bars": null,
                   "ims_registered": null, "in_call": null},
         "sms_storage": {"used": null, "total": null}, "server_ts": 1, "version": "x"}
        """#
        let s = try JSONDecoder().decode(GatewayStatus.self, from: Data(json.utf8))
        #expect(s.modem == ModemStatus(online: true))
        #expect(s.smsStorage == nil)
    }

    @Test func credentials() throws {
        let c = Credentials(baseURL: URL(string: "https://gw.example.com:8443/gw")!, deviceID: "d_1", token: "t", pushKey: "k")
        let data = try JSONEncoder().encode(c)
        #expect(try JSONDecoder().decode(Credentials.self, from: data) == c)
    }

    @Test func deviceInfo() throws {
        let info = DeviceInfo(name: "iPhone", apnsToken: "aa", voipToken: "bb", pushEnvironment: .production,
                              bundleID: "app.simlink", appVersion: "1.0", osVersion: "27.1", locale: "zh_CN")
        let data = try JSONEncoder().encode(info)
        #expect(try JSONDecoder().decode(DeviceInfo.self, from: data) == info)
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj.keys.sorted() == ["apns_token", "app_version", "bundle_id", "locale", "name", "os_version", "push_env", "voip_token"])
    }

    @Test func millisecondsRoundTrip() {
        let d = Date(millisecondsSince1970: 1797741307982)
        #expect(d.millisecondsSince1970 == 1797741307982)
    }
}

@Suite("CredentialStore")
struct CredentialStoreTests {
    static let sample = Credentials(baseURL: URL(string: "https://gw.example.com")!, deviceID: "d", token: "t", pushKey: "k")

    @Test func inMemory() throws {
        let store = InMemoryCredentialStore()
        #expect(try store.load() == nil)
        try store.save(Self.sample)
        #expect(try store.load() == Self.sample)
        try store.clear()
        #expect(try store.load() == nil)
        try store.clear() // 没有也不算错
    }

    @Test func inMemoryPreloaded() throws {
        #expect(try InMemoryCredentialStore(Self.sample).load() == Self.sample)
    }

    @Test func keychainQueryShape() {
        let store = KeychainCredentialStore(service: "app.simlink.gateway", accessGroup: "TEAMID.app.simlink.shared")
        let q = store.baseQuery()
        #expect(q[kSecClass as String] as? String == kSecClassGenericPassword as String)
        #expect(q[kSecAttrService as String] as? String == "app.simlink.gateway")
        #expect(q[kSecAttrAccount as String] as? String == "gateway")
        #expect(q[kSecAttrAccessGroup as String] as? String == "TEAMID.app.simlink.shared")
        #expect(q[kSecUseDataProtectionKeychain as String] as? Bool == true)

        let noGroup = KeychainCredentialStore(service: "s").baseQuery()
        #expect(noGroup[kSecAttrAccessGroup as String] == nil)
    }
}
