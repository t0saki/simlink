import CryptoKit
import Foundation
import Security
import SimlinkCore
import Testing
import UserNotifications

/// 通知服务扩展的入口类（`SimlinkNotificationService/NotificationService.swift` 也编进了这个测试包）。
/// 模拟器上 `simctl push` 不经过扩展，所以在这里直接调它的 `didReceive`，负载用 mock 加密函数生成的固定向量。
@Suite("通知服务扩展")
struct NotificationServiceTests {
    // mock 的 encrypt_push 生成的固定向量（docs/api.md 5.4 末尾，两边测试共用）。
    static let pushKey = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
    static let smsEnc = "yv66vvrO263eyviI8YHUT94WKjl8K3/kTiixBy8M4HO9dg4NbOUkU10J9Roa9STTRz3a1M76pIuyEsnP1bwG0EQqCfAXqkMF"
        + "j9dY/u23u/rJrc9AtVyj+DSXFq6QU4b9eAnhLdrIEQI2o7zI+EL+xbWfhNsoB2ougogrrIWYKGz++ainGSF8XARy1vAIDjc1"
        + "h0JKn+MQLnqpcL6ChvgUJbQsjBQ9ZvdpQDWbpxUMRGTXjekL"
    static var key: SymmetricKey { PushCipher.key(fromBase64: pushKey)! }

    /// 和服务端发来的一样：占位文案 + mutable-content + enc。
    func request(_ userInfo: [AnyHashable: Any], title: String = "新短信") -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = title
        content.threadIdentifier = "5f0c9e1b7a2d4c3e"
        content.userInfo = userInfo
        return UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    }

    var smsUserInfo: [AnyHashable: Any] {
        ["aps": ["mutable-content": 1], "v": 1, "type": "sms", "id": "m_27ad30b935f857ee", "enc": Self.smsEnc]
    }

    /// 语言默认固定成简体中文（断言按中文原文写），不受跑测试的模拟器语言影响。
    func run(
        _ request: UNNotificationRequest, key: SymmetricKey? = Self.key, language: AppLanguage = .simplifiedChinese,
        contactName: @escaping (PeerID) -> String? = { _ in nil },
        configure: (NotificationService) -> Void = { _ in }
    ) -> [UNNotificationContent] {
        let service = NotificationService()
        service.loadKey = { key }
        service.contactName = contactName
        service.language = language
        configure(service)
        var delivered: [UNNotificationContent] = []
        service.didReceive(request) { delivered.append($0) }
        service.serviceExtensionTimeWillExpire() // 交过了就不再交
        return delivered
    }

    @Test("mock 加密的短信：标题号码、副标题验证码、正文原样，peer 写回 userInfo")
    func decryptsSMS() throws {
        let delivered = run(request(smsUserInfo))
        #expect(delivered.count == 1)
        let c = try #require(delivered.first)
        #expect(c.title == "95588")
        #expect(c.subtitle == "验证码 482913")
        #expect(c.body == "【工商银行】验证码 482913，5分钟内有效。")
        #expect(c.threadIdentifier == PushCipher.threadIdentifier(peer: "95588", key: Self.key))
        #expect(c.userInfo["peer"] as? String == "95588")
        #expect(c.userInfo["id"] as? String == "m_27ad30b935f857ee", "原有字段保留")
        // 服务端不带 category，扩展按内容设：有号码可回就带回复，识别出验证码不另加按钮。
        #expect(c.categoryIdentifier == NotificationCategory.reply.rawValue)
        #expect(c.userInfo["code"] == nil)
        #expect(c.userInfo["code_kind"] == nil)
    }

    @Test("查到联系人时标题换成姓名")
    func usesContactName() throws {
        var asked: [PeerID] = []
        let delivered = run(request(smsUserInfo)) {
            asked.append($0)
            return "工商银行"
        }
        #expect(asked == ["95588"])
        #expect(delivered.first?.title == "工商银行")
    }

    @Test("未接来电：标题固定、正文是号码")
    func decryptsMissedCall() throws {
        let callID = "dc8ea890-9f25-46c2-bb8c-ee4b9e75f833"
        let plain = #"{"title": "未接来电", "body": "+862158881234", "peer": "+862158881234", "id": "\#(callID)", "ts": 1}"#
        let sealed = try AES.GCM.seal(Data(plain.utf8), using: Self.key)
        let info: [AnyHashable: Any] = [
            "v": 1, "type": "call_missed", "call_id": callID, "enc": try #require(sealed.combined).base64EncodedString(),
        ]
        let c = try #require(run(request(info, title: "未接来电")).first)
        #expect(c.title == "未接来电")
        #expect(c.body == "021 5888 1234")
        #expect(c.userInfo["peer"] as? String == "+862158881234")
        #expect(NotificationDestination(userInfo: c.userInfo) == .call(id: callID))
        #expect(c.categoryIdentifier == NotificationCategory.callBack.rawValue)
    }

    @Test("英文：副标题里验证码的叫法、未接来电的标题、隐藏号码跟着语言走，正文和号码分组不变")
    func decryptsInEnglish() throws {
        let sms = try #require(run(request(smsUserInfo), language: .english).first)
        #expect(sms.title == "95588")
        #expect(sms.subtitle == "Code 482913")
        #expect(sms.body == "【工商银行】验证码 482913，5分钟内有效。")

        for (peer, body) in [("+862158881234", "021 5888 1234"), ("", "Unknown Number")] {
            let callID = "dc8ea890-9f25-46c2-bb8c-ee4b9e75f833"
            let plain = #"{"title": "", "body": "", "peer": "\#(peer)", "id": "\#(callID)", "ts": 1}"#
            let sealed = try AES.GCM.seal(Data(plain.utf8), using: Self.key)
            let info: [AnyHashable: Any] = [
                "v": 1, "type": "call_missed", "call_id": callID, "enc": try #require(sealed.combined).base64EncodedString(),
            ]
            let c = try #require(run(request(info), language: .english).first)
            #expect(c.title == "Missed Call")
            #expect(c.body == body)
        }
    }

    @Test("没有密钥、解不开、不是短信或未接来电：原样交出占位文案，只交一次")
    func fallsBackToPlaceholder() throws {
        var tampered = smsUserInfo
        tampered["enc"] = String(Self.smsEnc.dropLast(4)) + "AAA="
        var other = smsUserInfo
        other["type"] = "test"
        for (name, req, key) in [
            ("没有密钥", request(smsUserInfo), nil),
            ("密文被改过", request(tampered), Self.key),
            ("测试推送", request(other), Self.key),
            ("换了密钥", request(smsUserInfo), SymmetricKey(size: .bits256)),
        ] as [(String, UNNotificationRequest, SymmetricKey?)] {
            let delivered = run(req, key: key)
            #expect(delivered.count == 1, "\(name)")
            #expect(delivered.first?.title == "新短信" && delivered.first?.subtitle == "", "\(name)")
            #expect(delivered.first?.threadIdentifier == "5f0c9e1b7a2d4c3e", "\(name)")
            #expect(delivered.first?.userInfo["peer"] == nil, "\(name)")
            #expect(delivered.first?.categoryIdentifier == "", "\(name)：占位通知没有按钮")
        }
    }

    @Test("查通讯录时到期：交出解密后不带姓名的版本，查完也不再交第二次")
    func expiresDuringContactLookup() throws {
        var service: NotificationService?
        let delivered = run(request(smsUserInfo), contactName: { _ in
            service?.serviceExtensionTimeWillExpire()
            return "太晚了"
        }, configure: { service = $0 })
        #expect(delivered.count == 1)
        #expect(delivered.first?.title == "95588")
        #expect(delivered.first?.subtitle == "验证码 482913")
    }
}

/// 推送 `aps.alert` 里的 `title-loc-key` / `loc-key`（docs/api.md 5.2、5.3）由系统在 app 主 bundle 的 Localizable 里查。
@Suite("推送占位文案的 loc-key")
struct PushLocKeyTests {
    @Test("主 bundle 里中英文都有，键名和服务端发的一致", arguments: [
        ("PUSH_SMS_TITLE", "新短信", "New Text Message"),
        ("PUSH_SMS_BODY", "新短信", "You received a new text message."),
        ("PUSH_MISSED_CALL_TITLE", "未接来电", "Missed Call"),
        ("PUSH_MISSED_CALL_BODY", "未接来电", "You missed a call."),
    ])
    func keysInMainBundle(key: String, chinese: String, english: String) throws {
        for (language, expected) in [("zh-Hans", chinese), ("en", english)] {
            let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"), "\(language)")
            let bundle = try #require(Bundle(path: path))
            #expect(bundle.localizedString(forKey: key, value: nil, table: nil) == expected, "\(language)")
        }
    }

    @Test("不支持的语言由系统按开发区域回退：主 bundle 的开发区域是英文")
    func developmentRegionIsEnglish() {
        #expect(Bundle.main.developmentLocalization == "en")
        #expect(Set(Bundle.main.localizations).isSuperset(of: ["zh-Hans", "en"]))
    }
}

/// 宿主 app 的 Keychain 访问组（模拟器上也按 entitlements 生效）。条目用一次性的 service，不碰真正的配对凭据和推送密钥。
@Suite("Keychain 访问组", .serialized)
struct KeychainAccessGroupTests {
    @Test("构建时把带 Team 前缀的共享组名展开进了 Info.plist")
    func sharedGroupInInfoPlist() throws {
        let group = try #require(KeychainPushKeyStore.sharedAccessGroup())
        #expect(group.hasSuffix(".shared"))
        #expect(!group.hasPrefix(Bundle.main.bundleIdentifier ?? "-"), "应带 Team ID 前缀")
    }

    @Test("共享组里的推送密钥能写、读、删，可访问性是首次解锁后、仅本机")
    func sharedGroupRoundTrip() throws {
        let group = try #require(KeychainPushKeyStore.sharedAccessGroup())
        let store = KeychainPushKeyStore(accessGroup: group, service: "simlink.push-key.test-\(UUID().uuidString)")
        defer { try? store.clear() }
        try store.save("a")
        try store.save("b")
        #expect(try store.load() == "b")
        let attrs = try attributes(service: store.service)
        #expect(attrs[kSecAttrAccessGroup as String] as? String == group)
        #expect(attrs[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        try store.clear()
        #expect(try store.load() == nil)
    }

    @Test("不指定访问组的新条目（配对凭据）仍落在 app 自己的组，不在共享组")
    func defaultGroupIsAppOwn() throws {
        let shared = try #require(KeychainPushKeyStore.sharedAccessGroup())
        let store = KeychainCredentialStore(service: "simlink.gateway.test-\(UUID().uuidString)")
        defer { try? store.clear() }
        try store.save(Credentials(baseURL: URL(string: "http://127.0.0.1:9")!, deviceID: "d", token: "t", pushKey: "k"))
        let attrs = try attributes(service: store.service)
        #expect(attrs[kSecAttrAccessGroup as String] as? String == String(shared.dropLast(".shared".count)))
    }

    private func attributes(service: String) throws -> [String: Any] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        try #require(status == errSecSuccess, "SecItemCopyMatching: \(status)")
        return try #require(out as? [String: Any])
    }
}
