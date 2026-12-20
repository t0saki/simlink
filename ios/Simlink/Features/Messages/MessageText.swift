import Foundation
import SimlinkCore
import SwiftUI

/// 气泡里显示的正文：链接、电话号码可点，验证码加粗高亮。纯函数，可在后台算。
nonisolated enum MessageText {
    /// 电话号码链接用的 scheme：点了由对话页接住，弹"用这张卡呼叫 / 发信息 / 复制"，而不是交给系统电话。
    static let phoneScheme = "simlink-phone"

    static func attributed(_ body: String, code: VerificationCode?, isOutgoing: Bool) -> AttributedString {
        var text = AttributedString(body)
        let codeRange = code.flatMap { Range($0.range, in: text) }

        for match in detectLinks(in: body) {
            guard let stringRange = Range(match.range, in: body),
                  let range = Range(stringRange, in: text) else { continue }
            // 和验证码重叠的不当链接，免得点码时跳出拨号。
            if let codeRange, range.overlaps(codeRange) { continue }
            text[range].link = match.url
            text[range].swiftUI.underlineStyle = .single
            // 自己的气泡是强调色底，链接默认也是强调色，会看不见。
            if isOutgoing { text[range].swiftUI.foregroundColor = .white }
        }

        if let codeRange {
            text[codeRange].inlinePresentationIntent = .stronglyEmphasized
            text[codeRange].swiftUI.kern = 0.5
        }
        return text
    }

    struct Link {
        var range: NSRange
        var url: URL
    }

    /// 正文里的网址和电话号码。
    static func detectLinks(in body: String) -> [Link] {
        let types: NSTextCheckingResult.CheckingType = [.link, .phoneNumber]
        guard let detector = try? NSDataDetector(types: types.rawValue) else { return [] }
        let whole = NSRange(body.startIndex..., in: body)
        return detector.matches(in: body, range: whole).compactMap { match in
            switch match.resultType {
            case .link:
                guard let url = match.url else { return nil }
                return Link(range: match.range, url: url)
            case .phoneNumber:
                guard let number = match.phoneNumber, let url = phoneURL(for: number) else { return nil }
                return Link(range: match.range, url: url)
            default:
                return nil
            }
        }
    }

    static func phoneURL(for number: String) -> URL? {
        var components = URLComponents()
        components.scheme = phoneScheme
        components.host = "number"
        components.queryItems = [URLQueryItem(name: "n", value: number)]
        return components.url
    }

    /// 从 `phoneURL` 里取回号码。
    static func phoneNumber(from url: URL) -> String? {
        guard url.scheme == phoneScheme else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "n" }?.value
    }

    /// 搜索结果里把命中的部分加粗。ASCII 字母不分大小写，与数据库的 LIKE 一致。
    static func highlighted(_ text: String, matching query: String) -> AttributedString {
        var result = AttributedString(text)
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return result }
        var searchStart = text.startIndex
        while let found = text.range(of: keyword, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
            if let range = Range(found, in: result) {
                result[range].inlinePresentationIntent = .stronglyEmphasized
                result[range].swiftUI.foregroundColor = .primary
            }
            searchStart = found.upperBound
        }
        return result
    }

    /// 搜索结果的摘要：命中处前面留一点上下文，太长的开头用省略号代替。
    static func snippet(_ body: String, around query: String, leading: Int = 12) -> String {
        let flat = body.replacingOccurrences(of: "\n", with: " ")
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, let found = flat.range(of: keyword, options: .caseInsensitive) else { return flat }
        let distance = flat.distance(from: flat.startIndex, to: found.lowerBound)
        guard distance > leading else { return flat }
        let start = flat.index(found.lowerBound, offsetBy: -leading)
        return "…" + flat[start...]
    }
}
