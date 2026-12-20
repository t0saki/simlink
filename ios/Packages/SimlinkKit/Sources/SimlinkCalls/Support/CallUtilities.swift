import Foundation

/// DTMF 按键校验。
public enum DTMF {
    /// 只接受 0-9 * #（不含 A-D，电话键盘上没有）。
    public static let allowedCharacters: Set<Character> = Set("0123456789*#")

    /// 非空且每个字符都在 `allowedCharacters` 里。
    public static func isValid(_ digits: String) -> Bool {
        !digits.isEmpty && digits.allSatisfy(allowedCharacters.contains)
    }
}

/// 通话时长显示：不足一小时 `m:ss`，否则 `h:mm:ss`。负数和非有限值按 0 处理。
public enum CallDurationFormat {
    public static func string(from interval: TimeInterval) -> String {
        let total = interval.isFinite ? max(0, Int(interval.rounded(.down))) : 0
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return "\(hours):\(twoDigits(minutes)):\(twoDigits(seconds))"
        }
        return "\(minutes):\(twoDigits(seconds))"
    }

    private static func twoDigits(_ n: Int) -> String {
        n < 10 ? "0\(n)" : "\(n)"
    }
}

/// 从粘贴的文字里取出要拨的号码（拨号盘粘贴用）。纯函数。
///
/// 只取第一个号码：分机、多号码的分隔（逗号、分号、顿号、"转"、"ext"、换行、斜杠，以及完整号码之后的 `#`）
/// 后面的都不要，否则会拼成一串错误的长号码。括号、空格、横线、点照常去掉；全角先折半角；日期不算号码。
public enum DialInput {
    public static func firstNumber(in text: String) -> String {
        let folded = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        for segment in segments(of: folded) {
            if let number = number(in: segment) { return number }
        }
        return ""
    }

    /// 号码内部允许出现的字符（含会被去掉的分隔符）。
    private static let phoneCharacters = Set("0123456789+*# -().\u{00A0}")
    private static let hardSeparators = Set(",;、/\n\r")

    /// 按分机 / 多号码分隔符切段。
    private static func segments(of text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var digitCount = 0
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            let isExt = ch.lowercased() == "e" && i + 2 < chars.count
                && String(chars[i...(i + 2)]).lowercased() == "ext"
            // `#` 只在已经有一个完整号码之后才算分机分隔，`*#06#` 这类按键串原样保留。
            let isExtensionHash = ch == "#" && digitCount >= 7
            if hardSeparators.contains(ch) || ch == "转" || isExt || isExtensionHash {
                result.append(current)
                current = ""
                digitCount = 0
                i += isExt ? 3 : 1
                continue
            }
            if ch.isASCII, ch.isNumber { digitCount += 1 }
            current.append(ch)
            i += 1
        }
        result.append(current)
        return result
    }

    /// 段内由号码字符组成的第一串像号码的内容（至少 3 位数字或是 `*#` 按键串、不是日期）；没有返回 nil。
    private static func number(in segment: String) -> String? {
        var runs: [String] = []
        var current = ""
        for ch in segment {
            if phoneCharacters.contains(ch) {
                current.append(ch)
            } else {
                runs.append(current)
                current = ""
            }
        }
        runs.append(current)
        for run in runs where !isDate(run) {
            let digits = run.filter { $0.isASCII && $0.isNumber }
            let isKeyCode = !digits.isEmpty && run.contains(where: { $0 == "*" || $0 == "#" })
            guard digits.count >= 3 || isKeyCode else { continue }
            var out = ""
            for ch in run where "0123456789+*#".contains(ch) {
                if ch == "+", !out.isEmpty { continue }
                out.append(ch)
            }
            return out
        }
        return nil
    }

    private static func isDate(_ run: String) -> Bool {
        run.trimmingCharacters(in: .whitespaces).wholeMatch(of: /\d{4}[-.]\d{1,2}[-.]\d{1,2}/) != nil
    }
}
