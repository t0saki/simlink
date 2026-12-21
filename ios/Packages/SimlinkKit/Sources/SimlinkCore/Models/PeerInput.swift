import Foundation

/// 用户手输或粘贴的号码 → 会话键（`PeerID`）。
///
/// 规则与服务端的规范化（docs/api.md 1.3）保持一致：模块所在地编号计划的 11 位手机号补国家码；带 `+` 的去掉分隔符原样保留；
/// `0086` 换成 `+86`；`00` + 其他国家码换成 `+`；`+86` 后面多写的长途冠字 `0`（`+86 (0)10 …`）去掉；
/// `0` 开头带区号的（`021 5888 1234`、`010 6234 5678`）去掉 `0` 补 `+86`；短号、通道号原样。
/// 全角数字、加号、括号、横线先折成半角。
/// `Peer` 把长途冠字 `0` 和 `+86` 视为等价，所以改写不会改变分类；
/// 万一对不上就退回去掉分隔符的原串，保证 `Peer(normalize(x)).kind` 等于 `x` 去掉分隔符后的分类。
public enum PeerInput {
    /// 规范化输入。纯函数、幂等；含字母等非号码字符的输入只做首尾去空白。
    public static func normalize(_ raw: String) -> PeerID {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(invisibles))
        let folded = foldFullwidth(trimmed)
        let stripped = String(String.UnicodeScalarView(folded.unicodeScalars.filter { !isSeparator($0) }))
        guard !stripped.isEmpty else { return "" }

        let hasPlus = stripped.hasPrefix("+")
        let body = hasPlus ? stripped.dropFirst() : Substring(stripped)
        guard !body.isEmpty, body.unicodeScalars.allSatisfy(isASCIIDigit) else {
            // 字母发件人等：不动内容，只去首尾空白。
            return trimmed
        }

        let candidate: String
        if hasPlus {
            candidate = "+" + dropTrunkZeroAfter86(body)
        } else if body.hasPrefix("0086") {
            candidate = "+" + dropTrunkZeroAfter86(body.dropFirst(2))
        } else if isInternationalPrefixed(body) {
            candidate = "+" + body.dropFirst(2)
        } else if isMainlandMobile(body) {
            candidate = "+86" + body
        } else if isTrunkPrefixedLandline(body) {
            candidate = "+86" + body.dropFirst()
        } else {
            candidate = stripped
        }

        // 兜底：和 Peer 的分类对不上的改写不要。
        guard candidate == stripped || Peer(candidate).kind == Peer(stripped).kind else { return stripped }
        return candidate
    }

    /// 全角数字、加号、括号、横线和全角空格折成半角；其他字符不动。
    /// 从网页、聊天记录粘贴的号码常是全角，`Peer`、`EmergencyNumbers` 入口也用它。
    static func foldFullwidth(_ s: String) -> String {
        guard s.unicodeScalars.contains(where: { $0.value >= 0x3000 }) else { return s }
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            switch u.value {
            case 0xFF10...0xFF19: out.append(Unicode.Scalar(u.value - 0xFF10 + 0x30)!)
            case 0xFF0B: out.append("+")
            case 0xFF08: out.append("(")
            case 0xFF09: out.append(")")
            case 0xFF0D: out.append("-")
            case 0x3000: out.append(" ")
            default: out.append(u)
            }
        }
        return String(out)
    }

    // MARK: - 规则

    /// `86` 开头的国家码部分后面紧跟单个长途冠字 `0`（`860 10…`、`860 138…`）时去掉这个 `0`。
    /// 入参不含 `+`。
    private static func dropTrunkZeroAfter86(_ digits: Substring) -> String {
        let rest = digits.dropFirst(2)
        guard digits.hasPrefix("86"), rest.count >= 2, rest.hasPrefix("0"), !rest.hasPrefix("00") else {
            return String(digits)
        }
        return "86" + rest.dropFirst()
    }

    /// 国际冠字 `00` + 非 86 国家码（`0065…`、`00852…`）。和 `Peer` 的判断一致：总长要大于 4。
    private static func isInternationalPrefixed(_ s: Substring) -> Bool {
        guard s.hasPrefix("00"), s.count > 4, let first = s.dropFirst(2).first else { return false }
        return first != "0"
    }

    private static func isMainlandMobile(_ s: Substring) -> Bool {
        guard s.count == 11, s.hasPrefix("1"), let second = s.dropFirst().first else { return false }
        return ("3"..."9").contains(second)
    }

    /// `0` + 区号 + 号码，总长 10–12 位（服务端：`0[1-9]\d{8,10}`）。`00` 开头是国际冠字，不在此列。
    private static func isTrunkPrefixedLandline(_ s: Substring) -> Bool {
        s.hasPrefix("0") && !s.hasPrefix("00") && (10...12).contains(s.count)
    }

    private static func isASCIIDigit(_ u: Unicode.Scalar) -> Bool {
        ("0"..."9").contains(u)
    }

    /// 号码里常见的分隔符，以及从通讯录粘贴时夹带的不可见字符。
    private static func isSeparator(_ u: Unicode.Scalar) -> Bool {
        if CharacterSet.whitespacesAndNewlines.contains(u) || invisibles.contains(u) { return true }
        switch u {
        case "-", "(", ")", ".", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2014}", "\u{FF0D}", "\u{FF08}", "\u{FF09}":
            return true
        default:
            return false
        }
    }

    /// Unicode 格式字符（方向标记、零宽字符等）。
    private static let invisibles: CharacterSet = .init(charactersIn: "\u{200B}\u{200C}\u{200D}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2060}\u{2066}\u{2067}\u{2068}\u{2069}\u{FEFF}")
}
