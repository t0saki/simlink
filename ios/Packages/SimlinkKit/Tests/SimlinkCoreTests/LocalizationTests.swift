import CryptoKit
import Foundation
import Testing
@testable import SimlinkCore

@Suite("多语言")
struct LocalizationTests {
    @Test("按偏好顺序找第一个支持的语言，都不支持时用英文（不回退到源语言中文）", arguments: [
        (["zh-Hans-SG", "en-US"], AppLanguage.simplifiedChinese),
        (["zh-Hans"], .simplifiedChinese),
        (["zh-CN"], .simplifiedChinese),
        (["zh"], .simplifiedChinese),
        (["yue-Hans-CN"], .simplifiedChinese),
        (["en-US", "zh-Hans"], .english),
        (["en-GB"], .english),
        (["fr"], .english),
        (["de", "fr"], .english),
        (["zh-Hant"], .english),
        (["zh-TW"], .english),
        (["zh-HK"], .english),
        (["zh-Hant-HK", "zh-Hans"], .simplifiedChinese),
        (["fr", "zh-Hans"], .simplifiedChinese),
        ([], .english),
    ])
    func resolve(preferred: [String], expected: AppLanguage) {
        #expect(AppLanguage.resolve(preferredLanguages: preferred) == expected)
    }

    @Test("同一处文案按指定的语言取：中文是 key 本身，英文来自 String Catalog")
    func lookup() {
        #expect(Peer("").displayNumber(in: .simplifiedChinese) == "未知号码")
        #expect(Peer("").displayNumber(in: .english) == "Unknown Number")
        // 号码分组是国内号码的书写习惯，不随语言变。
        #expect(Peer("+8613800138000").displayNumber(in: .english) == "138 0013 8000")
        #expect(VerificationCode.Kind.verification.label(in: .english) == "Code")
        #expect(VerificationCode.Kind.pickup.label(in: .english) == "Pickup Code")
        #expect(VerificationCode.Kind.pickup.label(in: .simplifiedChinese) == "取件码")
    }

    @Test("认识的错误码用自己的说法，不认识的返回 nil（调用方再回退到服务端的 message）")
    func gatewayErrorCodes() {
        #expect(GatewayError.message(forCode: "emergency_blocked", in: .english) == "The gateway doesn't allow emergency calls")
        #expect(GatewayError.message(forCode: "bad_code", in: .simplifiedChinese) == "配对码无效或已过期")
        #expect(GatewayError.message(forCode: "rate_limited", in: .english) == "Too many requests; try again later")
        #expect(GatewayError.message(forCode: "bad_number", in: .english) == nil)
    }

    @Test("扩展里的通知文案按指定语言排版：标题、副标题里的叫法，隐藏号码")
    func pushContentInEnglish() throws {
        let key = SymmetricKey(data: Data(0..<32))
        let sms = try #require(PushPlaintext.decode(
            #"{"title": "95588", "body": "【工商银行】验证码 482913，5分钟内有效。", "peer": "95588", "id": "m_1", "ts": 1}"#))
        let content = try #require(PushNotificationContent.make(
            kind: .sms, plain: sms, key: key, language: .english, contactName: { _ in nil }))
        #expect(content.title == "95588")
        #expect(content.subtitle == "Code 482913")
        #expect(content.body == "【工商银行】验证码 482913，5分钟内有效。", "正文是数据，不翻译")

        let missed = try #require(PushPlaintext.decode(
            #"{"title": "未接来电", "body": "", "peer": "", "id": "c", "ts": 1}"#))
        let call = try #require(PushNotificationContent.make(
            kind: .missedCall, plain: missed, key: key, language: .english, contactName: { _ in nil }))
        #expect(call.title == "Missed Call")
        #expect(call.body == "Unknown Number")
        #expect(PushNotificationText.missedCallTitle(in: .simplifiedChinese) == "未接来电")
    }

    @Test("通知上的操作按钮按指定语言取")
    func notificationActionsInEnglish() {
        #expect(NotificationActionID.reply.title(in: .english) == "Reply")
        #expect(NotificationActionID.copyCode.title(in: .english) == "Copy Code")
        #expect(NotificationActionID.callBack.title(in: .english) == "Call Back")
        #expect(NotificationActionID.replyPlaceholder(in: .english) == "Text Message")
        #expect(NotificationActionID.replySendButton(in: .english) == "Send")
        #expect(NotificationActionID.callBack.title(in: .simplifiedChinese) == "回拨")
    }

    @Test("三个 target 代码里取的每一句文案，String Catalog 里都有英文")
    func catalogsCoverEveryLiteral() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources").standardized
        for target in ["SimlinkCore", "SimlinkCalls", "SimlinkStore"] {
            let dir = sources.appending(path: target)
            let catalog = try Catalog(url: dir.appending(path: "Resources/Localizable.xcstrings"))
            let keys = try LiteralScanner.localizedKeys(in: dir)
            #expect(!keys.isEmpty, "\(target) 里没扫到文案")
            for key in keys {
                #expect(catalog.english[Catalog.normalized(key)] != nil, "\(target) 缺英文：\(key)")
            }
            // 反过来：catalog 里没人用的 key 也是错（多半是改了代码里的原文、忘了改 catalog）。
            let used = Set(keys.map(Catalog.normalized))
            for stale in catalog.english.keys where !used.contains(stale) {
                Issue.record("\(target) 的 catalog 里有代码不再用的 key：\(stale)")
            }
        }
    }
}

private extension PushPlaintext {
    static func decode(_ json: String) -> PushPlaintext? {
        try? JSONDecoder().decode(PushPlaintext.self, from: Data(json.utf8))
    }
}

/// 源码里的 String Catalog：只关心每个 key 有没有英文。
private struct Catalog {
    /// 归一化后的 key → 英文。
    var english: [String: String] = [:]

    init(url: URL) throws {
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try #require(json["strings"] as? [String: [String: Any]])
        for (key, entry) in strings {
            let en = (entry["localizations"] as? [String: Any])?["en"] as? [String: Any]
            let unit = en?["stringUnit"] as? [String: Any]
            let plural = (en?["variations"] as? [String: Any])?["plural"] as? [String: Any]
            if let value = unit?["value"] as? String ?? (plural?["other"] as? [String: Any]).flatMap({
                ($0["stringUnit"] as? [String: Any])?["value"] as? String
            }) {
                english[Self.normalized(key)] = value
            }
        }
    }

    /// 代码里的插值 `\(…)` 和 catalog 里的格式符（`%@`、`%lld`）都换成同一个占位符再比。
    static func normalized(_ key: String) -> String {
        key.replacing(/%(\d+\$)?(@|lld|ld|d|f|lf)/, with: "%")
    }
}

/// 扫出 `localized("…")` 里的字面量，插值换成 `%`。
private enum LiteralScanner {
    static func localizedKeys(in directory: URL) throws -> [String] {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        return try files.flatMap { try keys(in: String(contentsOf: $0, encoding: .utf8)) }
    }

    static func keys(in source: String) -> [String] {
        var result: [String] = []
        var rest = Substring(source)
        while let start = rest.range(of: "localized(\"") {
            var chars = rest[start.upperBound...].makeIterator()
            var key = ""
            var consumed = 0
            scan: while let c = chars.next() {
                consumed += 1
                switch c {
                case "\"": break scan
                case "\\":
                    guard let next = chars.next() else { break scan }
                    consumed += 1
                    if next == "(" {
                        // 跳过插值表达式，括号配对。
                        var depth = 1
                        while depth > 0, let inner = chars.next() {
                            consumed += 1
                            if inner == "(" { depth += 1 } else if inner == ")" { depth -= 1 }
                        }
                        key += "%"
                    } else {
                        key.append(next)
                    }
                default: key.append(c)
                }
            }
            result.append(key)
            rest = rest[rest.index(start.upperBound, offsetBy: consumed)...]
        }
        return result
    }
}
