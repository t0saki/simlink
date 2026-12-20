import CryptoKit
import Foundation
import Testing
@testable import SimlinkCore

@Suite("加密推送的解密与排版")
struct PushNotificationContentTests {
    // 和 mock 共用的固定向量（docs/api.md 5.4 末尾；mock-gateway/test_mock_gateway.py 的 PushCryptoTests 断言同一个 enc）。
    static let sharedKey = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=" // 0x00…0x1f
    static let sharedNonce: [UInt8] = [0xca, 0xfe, 0xba, 0xbe, 0xfa, 0xce, 0xdb, 0xad, 0xde, 0xca, 0xf8, 0x88]
    static let sharedPlain = #"{"title": "95588", "body": "【工商银行】验证码 482913，5分钟内有效。", "peer": "95588", "id": "m_27ad30b935f857ee", "ts": 1797741312987}"#
    static let sharedEnc = "yv66vvrO263eyviI8YHUT94WKjl8K3/kTiixBy8M4HO9dg4NbOUkU10J9Roa9STTRz3a1M76pIuyEsnP1bwG0EQqCfAXqkMF"
        + "j9dY/u23u/rJrc9AtVyj+DSXFq6QU4b9eAnhLdrIEQI2o7zI+EL+xbWfhNsoB2ougogrrIWYKGz++ainGSF8XARy1vAIDjc1"
        + "h0JKn+MQLnqpcL6ChvgUJbQsjBQ9ZvdpQDWbpxUMRGTXjekL"

    static var key: SymmetricKey { PushCipher.key(fromBase64: sharedKey)! }
    static let callID = "dc8ea890-9f25-46c2-bb8c-ee4b9e75f833"

    init() {
        // 断言按中文原文写：固定成简体中文，不受跑测试那台机器的语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    /// 系统交给扩展的 userInfo：JSON 经 Foundation 解码。
    func userInfo(_ json: String) throws -> [AnyHashable: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [AnyHashable: Any])
    }

    func enc(_ plain: [String: Any], key: SymmetricKey = Self.key) throws -> String {
        try PushCipher.seal(try JSONSerialization.data(withJSONObject: plain), key: key)
    }

    func sms(_ plain: [String: Any], id: String = "m_1", key: SymmetricKey = Self.key) throws -> [AnyHashable: Any] {
        [
            "aps": ["alert": ["title": "新短信", "body": "新短信"], "mutable-content": 1],
            "v": 1, "type": "sms", "id": id, "enc": try enc(plain, key: key),
        ]
    }

    func missed(_ plain: [String: Any], callID: String = Self.callID) throws -> [AnyHashable: Any] {
        [
            "aps": ["alert": ["title": "未接来电", "body": "未接来电"], "mutable-content": 1],
            "v": 1, "type": "call_missed", "call_id": callID, "enc": try enc(plain),
        ]
    }

    func smsPlain(peer: String, body: String, id: String = "m_1", extra: [String: Any] = [:]) -> [String: Any] {
        ["title": peer, "body": body, "peer": peer, "id": id, "ts": 1797741312987].merging(extra) { _, new in new }
    }

    func callPlain(peer: String, id: String = Self.callID) -> [String: Any] {
        ["title": "未接来电", "body": peer, "peer": peer, "id": id, "ts": 1797741308023]
    }

    // MARK: - 加密

    @Test("固定向量：同一密钥、nonce、明文，和 mock 得到同一个 enc")
    func sharedVector() throws {
        let nonce = try AES.GCM.Nonce(data: Self.sharedNonce)
        #expect(try PushCipher.seal(Data(Self.sharedPlain.utf8), key: Self.key, nonce: nonce) == Self.sharedEnc)
        #expect(PushCipher.open(Self.sharedEnc, key: Self.key) == Data(Self.sharedPlain.utf8))
    }

    @Test("固定向量解出来的推送：标题号码、正文原样、验证码进副标题")
    func sharedVectorRendered() throws {
        let info: [AnyHashable: Any] = ["v": 1, "type": "sms", "id": "m_27ad30b935f857ee", "enc": Self.sharedEnc]
        let content = try #require(PushNotificationContent.make(userInfo: info, key: Self.key) { _ in nil })
        #expect(content.title == "95588")
        #expect(content.subtitle == "验证码 482913")
        #expect(content.body == "【工商银行】验证码 482913，5分钟内有效。")
        #expect(content.userInfo == ["peer": "95588", "code": "482913", "code_kind": "verification"])
        #expect(content.category == .copyCodeAndReply)
    }

    @Test("篡改密文、tag、nonce，换密钥，截短，都解不开")
    func tamperingFails() throws {
        let raw = try #require(Data(base64Encoded: Self.sharedEnc))
        for index in [0, 12, raw.count - 17, raw.count - 1] { // nonce、密文开头、密文末尾、tag
            var bad = raw
            bad[index] ^= 0x01
            #expect(PushCipher.open(bad.base64EncodedString(), key: Self.key) == nil, "改第 \(index) 字节")
        }
        #expect(PushCipher.open(Self.sharedEnc, key: SymmetricKey(data: Data(count: 32))) == nil)
        #expect(PushCipher.open(raw.prefix(27).base64EncodedString(), key: Self.key) == nil)
        #expect(PushCipher.open("不是 base64", key: Self.key) == nil)
    }

    @Test("push_key 必须是 32 字节的标准 base64")
    func keyParsing() {
        #expect(PushCipher.key(fromBase64: Self.sharedKey) != nil)
        #expect(PushCipher.key(fromBase64: Data(count: 16).base64EncodedString()) == nil)
        #expect(PushCipher.key(fromBase64: "") == nil)
        #expect(PushCipher.key(fromBase64: "%%%") == nil)
    }

    @Test("thread 标识与服务端的 thread-id 一致：HMAC-SHA256(push_key, peer) 前 16 位十六进制")
    func threadIdentifier() {
        let id = PushCipher.threadIdentifier(peer: "95588", key: Self.key)
        let mac = HMAC<SHA256>.authenticationCode(for: Data("95588".utf8), using: Self.key)
        #expect(id == mac.map { String(format: "%02x", $0) }.joined().prefix(16).description)
        #expect(id.count == 16 && !id.contains("95588"))
        #expect(PushCipher.threadIdentifier(peer: "95588", key: Self.key) == id)
        #expect(PushCipher.threadIdentifier(peer: "10086", key: Self.key) != id)
    }

    // MARK: - 短信

    @Test("有联系人：标题用姓名；没有验证码时不设副标题")
    func smsWithContact() throws {
        var asked: [PeerID] = []
        let info = try sms(smsPlain(peer: "+8613800138000", body: "周末回来吗？"))
        let content = try #require(PushNotificationContent.make(userInfo: info, key: Self.key) {
            asked.append($0)
            return " 妈妈 "
        })
        #expect(asked == ["+8613800138000"])
        #expect(content.title == "妈妈")
        #expect(content.subtitle == "")
        #expect(content.body == "周末回来吗？")
        #expect(content.threadIdentifier == PushCipher.threadIdentifier(peer: "+8613800138000", key: Self.key))
        #expect(content.userInfo == ["peer": "+8613800138000"])
    }

    @Test("没有联系人：标题是格式化后的号码")
    func smsWithoutContact() throws {
        let mobile = try sms(smsPlain(peer: "+8613800138000", body: "hi"))
        #expect(PushNotificationContent.make(userInfo: mobile, key: Self.key) { _ in nil }?.title == "138 0013 8000")
        let blank = try sms(smsPlain(peer: "+862158881234", body: "hi"))
        #expect(PushNotificationContent.make(userInfo: blank, key: Self.key) { _ in "  " }?.title == "021 5888 1234")
    }

    @Test("字母发件人原样、隐藏号码叫\"未知号码\"，都不查通讯录")
    func smsNonNumericPeers() throws {
        var asked = 0
        let lookup: (PeerID) -> String? = { _ in
            asked += 1
            return "不该用上"
        }
        let apple = try sms(smsPlain(peer: "Apple", body: "Your Apple Account code is: 123456"))
        let a = try #require(PushNotificationContent.make(userInfo: apple, key: Self.key, contactName: lookup))
        #expect(a.title == "Apple")
        #expect(a.subtitle == "验证码 123456")
        let hidden = try sms(smsPlain(peer: "", body: "hi"))
        let h = try #require(PushNotificationContent.make(userInfo: hidden, key: Self.key, contactName: lookup))
        #expect(h.title == "未知号码")
        #expect(h.userInfo == ["peer": ""])
        #expect(asked == 0)
    }

    @Test("取件码用\"取件码\"的叫法，保留连字符")
    func pickupCode() throws {
        let info = try sms(smsPlain(peer: "1069012345678", body: "【菜鸟驿站】您的包裹已到站，取件码 3-2-1047，请尽快领取。"))
        let content = try #require(PushNotificationContent.make(userInfo: info, key: Self.key) { _ in nil })
        #expect(content.subtitle == "取件码 3-2-1047")
        #expect(content.subtitle == PushNotificationText.code(try #require(VerificationCode.detect(in: content.body))))
    }

    @Test("服务端截断过的正文末尾加省略号")
    func truncatedBody() throws {
        let info = try sms(smsPlain(peer: "10086", body: "很长", extra: ["truncated": true]))
        #expect(PushNotificationContent.make(userInfo: info, key: Self.key) { _ in nil }?.body == "很长…")
    }

    // MARK: - 未接来电

    @Test("未接来电：标题固定，正文是联系人或号码；call_id 大小写不敏感")
    func missedCall() throws {
        let info = try missed(callPlain(peer: "+862158881234"))
        let named = try #require(PushNotificationContent.make(userInfo: info, key: Self.key) { _ in "物业" })
        #expect(named.title == "未接来电")
        #expect(named.subtitle == "")
        #expect(named.body == "物业")
        #expect(named.userInfo == ["peer": "+862158881234"])
        #expect(PushNotificationContent.make(userInfo: info, key: Self.key) { _ in nil }?.body == "021 5888 1234")

        let upper = try missed(callPlain(peer: "", id: Self.callID.uppercased()))
        let hidden = try #require(PushNotificationContent.make(userInfo: upper, key: Self.key) { _ in nil })
        #expect(hidden.body == "未知号码")
    }

    // MARK: - 通知类别

    @Test("短信：有可回的号码才带回复，识别出码才带复制，都没有不设类别", arguments: [
        // 手机、服务短号、通道号、国际号码、固话都算有号码（能不能收到短信只提示，不拦）。
        ("+8613800138000", "周末回来吗？", NotificationCategory?.some(.reply)),
        ("10086", "您本月话费 58.00 元。", .reply),
        ("+862158881234", "hi", .reply),
        ("+14155550123", "hi", .reply),
        ("95588", "【工商银行】验证码 482913，5分钟内有效。", .copyCodeAndReply),
        ("1069012345678", "【菜鸟驿站】取件码 3-2-1047，请尽快领取。", .copyCodeAndReply),
        ("Apple", "Your Apple Account code is: 123456", .copyCode),
        ("", "验证码 482913", .copyCode),
        ("Apple", "Your order has shipped.", nil),
        ("", "hi", nil),
    ])
    func smsCategory(peer: String, body: String, expected: NotificationCategory?) throws {
        let info = try sms(smsPlain(peer: peer, body: body))
        let content = try #require(PushNotificationContent.make(userInfo: info, key: Self.key) { _ in nil })
        #expect(content.category == expected)
    }

    @Test("识别出的码和种类写进 userInfo；没有码时只有 peer")
    func codeInUserInfo() throws {
        let pickup = try sms(smsPlain(peer: "1069012345678", body: "【菜鸟驿站】您的包裹已到站，取件码 3-2-1047，请尽快领取。"))
        let p = try #require(PushNotificationContent.make(userInfo: pickup, key: Self.key) { _ in nil })
        #expect(p.userInfo == ["peer": "1069012345678", "code": "3-2-1047", "code_kind": "pickup"])
        #expect(VerificationCode.Kind(userInfoValue: p.userInfo[NotificationUserInfoKey.codeKind]) == .pickup)

        let apple = try sms(smsPlain(peer: "Apple", body: "Your Apple Account code is: 123456"))
        let a = try #require(PushNotificationContent.make(userInfo: apple, key: Self.key) { _ in nil })
        #expect(a.userInfo[NotificationUserInfoKey.code] == "123456")
        #expect(VerificationCode.Kind(userInfoValue: a.userInfo[NotificationUserInfoKey.codeKind]) == .verification)

        let plain = try sms(smsPlain(peer: "+8613800138000", body: "周末回来吗？"))
        #expect(PushNotificationContent.make(userInfo: plain, key: Self.key) { _ in nil }?.userInfo
            == ["peer": "+8613800138000"])
        // 认不出的种类按验证码处理（复制时会设过期）。
        #expect(VerificationCode.Kind(userInfoValue: nil) == .verification)
        #expect(VerificationCode.Kind(userInfoValue: "x") == .verification)
    }

    @Test("未接来电：有号码才能回拨，隐藏号码不设类别；不写码")
    func missedCallCategory() throws {
        let mobile = try #require(PushNotificationContent.make(
            userInfo: try missed(callPlain(peer: "+8613800138000")), key: Self.key) { _ in nil })
        #expect(mobile.category == .callBack)
        #expect(mobile.userInfo == ["peer": "+8613800138000"])
        let hidden = try #require(PushNotificationContent.make(
            userInfo: try missed(callPlain(peer: "")), key: Self.key) { _ in nil })
        #expect(hidden.category == nil)
        // 来电号码不会是字母串，但万一是也不能回拨。
        #expect(NotificationCategory.missedCall(peer: Peer("Apple")) == nil)
    }

    @Test("每个类别的操作按钮：复制在前、回复在后；标识稳定（存在已送达的通知里）")
    func categoryActions() {
        #expect(NotificationCategory.reply.actions == [.reply])
        #expect(NotificationCategory.copyCodeAndReply.actions == [.copyCode, .reply])
        #expect(NotificationCategory.copyCode.actions == [.copyCode])
        #expect(NotificationCategory.callBack.actions == [.callBack])
        #expect(NotificationCategory.allCases.map(\.rawValue)
            == ["simlink.sms.reply", "simlink.sms.code-reply", "simlink.sms.code", "simlink.call.missed"])
        #expect(NotificationActionID.allCases.map(\.rawValue)
            == ["simlink.reply", "simlink.copy-code", "simlink.call-back"])
    }

    @Test("操作按钮的字")
    func actionTitles() {
        #expect(NotificationActionID.reply.title() == "回复")
        #expect(NotificationActionID.copyCode.title() == "复制验证码")
        #expect(NotificationActionID.callBack.title() == "回拨")
        #expect(NotificationActionID.replyPlaceholder() == "短信")
        #expect(NotificationActionID.replySendButton() == "发送")
    }

    // MARK: - 失败时返回 nil（扩展保留占位文案）

    @Test("版本、类型、enc、字段、ID 不对都返回 nil")
    func rejects() throws {
        let good = try sms(smsPlain(peer: "95588", body: "hi"))
        #expect(PushNotificationContent.make(userInfo: good, key: Self.key) { _ in nil } != nil)

        func without(_ key: String, in info: [AnyHashable: Any]) -> [AnyHashable: Any] {
            var copy = info
            copy[key] = nil
            return copy
        }
        func with(_ key: String, _ value: Any, in info: [AnyHashable: Any]) -> [AnyHashable: Any] {
            var copy = info
            copy[key] = value
            return copy
        }
        let bad: [(String, [AnyHashable: Any])] = [
            ("没有 v", without("v", in: good)),
            ("v 是 2", with("v", 2, in: good)),
            ("v 是布尔", with("v", true, in: good)),
            ("没有 enc", without("enc", in: good)),
            ("enc 不是字符串", with("enc", 1, in: good)),
            ("不认识的 type", with("type", "test", in: good)),
            ("外层没有 id", without("id", in: good)),
            ("明文 id 对不上", with("id", "m_2", in: good)),
            ("换了密钥", try sms(smsPlain(peer: "95588", body: "hi"), key: SymmetricKey(size: .bits256))),
            ("明文缺 body", try sms(["title": "x", "peer": "95588", "id": "m_1", "ts": 1])),
            ("明文 ts 不是数字", try sms(smsPlain(peer: "95588", body: "hi", extra: ["ts": "1"]))),
            ("未接来电的 call_id 对不上", try missed(callPlain(peer: "1"), callID: UUID().uuidString)),
            ("未接来电缺 call_id", without("call_id", in: try missed(callPlain(peer: "1")))),
        ]
        for (name, info) in bad {
            #expect(PushNotificationContent.make(userInfo: info, key: Self.key) { _ in nil } == nil, "\(name)")
        }
        // 明文不是 JSON
        let garbage: [AnyHashable: Any] = [
            "v": 1, "type": "sms", "id": "m_1", "enc": try PushCipher.seal(Data("不是 JSON".utf8), key: Self.key),
        ]
        #expect(PushNotificationContent.make(userInfo: garbage, key: Self.key) { _ in nil } == nil)
    }

    // MARK: - 点开通知去哪儿

    @Test("扩展写回了 peer 就打开会话，未接来电按 call_id 打开详情，否则只切 tab")
    func destination() {
        #expect(NotificationDestination(userInfo: ["type": "sms", "peer": "95588"]) == .thread("95588"))
        #expect(NotificationDestination(userInfo: ["type": "sms", "peer": ""]) == .thread(""))
        #expect(NotificationDestination(userInfo: ["type": "sms"]) == .tab(.sms))
        #expect(NotificationDestination(userInfo: ["type": "call_missed", "call_id": Self.callID.uppercased()])
            == .call(id: Self.callID))
        #expect(NotificationDestination(userInfo: ["type": "call_missed", "call_id": "x"]) == .tab(.missedCall))
        #expect(NotificationDestination(userInfo: ["type": "call_missed"]) == .tab(.missedCall))
        #expect(NotificationDestination(userInfo: ["type": "test", "peer": "1"]) == .tab(.other))
    }

    // MARK: - 共享 Keychain 里的推送密钥

    @Test("内存版推送密钥存储：写、覆盖、删")
    func inMemoryPushKeyStore() throws {
        let store = InMemoryPushKeyStore()
        #expect(try store.load() == nil)
        try store.save("a")
        try store.save("a")
        #expect(try store.load() == "a")
        try store.save("b")
        #expect(try store.load() == "b")
        try store.clear()
        try store.clear()
        #expect(try store.load() == nil)
    }

    @Test("共享访问组名来自 Info.plist；缺失或没展开的构建设置不用")
    func sharedAccessGroupFromInfoPlist() throws {
        var dirs: [URL] = []
        defer { for dir in dirs { try? FileManager.default.removeItem(at: dir) } }
        // Bundle 按路径缓存 Info.plist，每次用新目录。
        func bundle(_ value: String?) throws -> Bundle {
            let dir = FileManager.default.temporaryDirectory.appending(path: "pushkey-\(UUID().uuidString).bundle")
            dirs.append(dir)
            try FileManager.default.createDirectory(at: dir.appending(path: "Contents"), withIntermediateDirectories: true)
            var info: [String: Any] = ["CFBundleIdentifier": "test.\(UUID().uuidString)"]
            info[KeychainPushKeyStore.infoPlistKey] = value
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: dir.appending(path: "Contents/Info.plist"))
            return try #require(Bundle(url: dir))
        }
        #expect(KeychainPushKeyStore.sharedAccessGroup(in: try bundle("ABCDE12345.com.example.simlink.shared"))
            == "ABCDE12345.com.example.simlink.shared")
        #expect(KeychainPushKeyStore.sharedAccessGroup(in: try bundle("$(AppIdentifierPrefix)x.shared")) == nil)
        #expect(KeychainPushKeyStore.sharedAccessGroup(in: try bundle("")) == nil)
        #expect(KeychainPushKeyStore.sharedAccessGroup(in: try bundle(nil)) == nil)
    }

    @Test("Keychain 版推送密钥存储的查询：显式带访问组、走 data protection keychain")
    func keychainQuery() {
        let store = KeychainPushKeyStore(accessGroup: "ABCDE12345.com.example.simlink.shared")
        let q = store.baseQuery()
        #expect(q[kSecAttrAccessGroup as String] as? String == "ABCDE12345.com.example.simlink.shared")
        #expect(q[kSecAttrService as String] as? String == "simlink.push-key")
        #expect(q[kSecUseDataProtectionKeychain as String] as? Bool == true)
    }
}
