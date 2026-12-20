import Foundation

/// 短信拆条估算，用于输入框下方的"将拆成 N 条"。
///
/// 全部字符都在 GSM 03.38 字符集里时按 GSM-7：单条 160，长短信每条 153（扩展字符占 2，且不会被拆到两条之间）；
/// 否则按 UCS-2：单条 70，长短信每条 67（按 UTF-16 码元计，emoji 占 2，代理对不拆开）。
/// 中文短信一律是 UCS-2。实际拆分由运营商决定，这里只是估算。
public struct SMSSegments: Hashable, Sendable {
    public enum Encoding: Hashable, Sendable {
        case gsm7
        case ucs2
    }

    public let encoding: Encoding
    /// 按编码计的长度：GSM-7 是 septet 数（扩展字符算 2），UCS-2 是 UTF-16 码元数。
    public let characters: Int
    /// 会被拆成几条。空文本为 0。
    public let segments: Int

    public init(encoding: Encoding, characters: Int, segments: Int) {
        self.encoding = encoding
        self.characters = characters
        self.segments = segments
    }

    public static func estimate(_ text: String) -> SMSSegments {
        if let units = gsm7Units(text) {
            return SMSSegments(encoding: .gsm7, characters: units.reduce(0, +),
                               segments: pack(units, single: 160, multi: 153))
        }
        let units = text.unicodeScalars.map { $0.value > 0xFFFF ? 2 : 1 }
        return SMSSegments(encoding: .ucs2, characters: units.reduce(0, +),
                           segments: pack(units, single: 70, multi: 67))
    }

    // MARK: - 内部

    /// 每个字符占几个单位，不可拆分。总量不超过 `single` 就是一条；否则按 `multi` 贪心装箱。
    static func pack(_ units: [Int], single: Int, multi: Int) -> Int {
        let total = units.reduce(0, +)
        if total == 0 { return 0 }
        if total <= single { return 1 }
        var count = 1
        var used = 0
        for u in units {
            if used + u > multi {
                count += 1
                used = 0
            }
            used += u
        }
        return count
    }

    /// 每个 Unicode 标量在 GSM-7 下占几个 septet；有不在字符集里的就返回 nil。
    static func gsm7Units(_ text: String) -> [Int]? {
        var out: [Int] = []
        out.reserveCapacity(text.unicodeScalars.count)
        for s in text.unicodeScalars {
            if gsmBasic.contains(s) {
                out.append(1)
            } else if gsmExtension.contains(s) {
                out.append(2)
            } else {
                return nil
            }
        }
        return out
    }

    /// GSM 03.38 基本字符集（不含 ESC）。
    static let gsmBasic: Set<Unicode.Scalar> = Set(
        ("@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?"
         + "¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà").unicodeScalars
    )

    /// 扩展字符集：需要 ESC 前缀，各占 2 个 septet。
    static let gsmExtension: Set<Unicode.Scalar> = Set("\u{0C}^{}\\[~]|€".unicodeScalars)
}
