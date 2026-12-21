import Foundation

/// 短信里的验证码 / 取件码识别。纯函数，规则式。
///
/// 规则：必须有关键词（验证码、code、OTP、取件码……），再在关键词附近（同一句内，后面优先）找
/// 4–8 位数字；取件码还允许 `3-2-1047` 这样带连字符的串，验证码允许 `123-456` 这样两段、每段 3–4 位的串。
/// 宁可漏报不可误报：
/// 金额、尾号、日期时间、电话、流量这类数字会被排除。
public struct VerificationCode: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// 登录/支付验证码。
        case verification
        /// 快递、外卖取件码。
        case pickup

        /// 界面和通知里的叫法："验证码" / "取件码"。app 内横幅、列表和通知服务扩展共用这一处。
        public var label: String { label(in: .current) }

        public func label(in language: AppLanguage) -> String {
            switch self {
            case .verification: localized("验证码", in: language)
            case .pickup: localized("取件码", in: language)
            }
        }
    }

    /// 要复制的串（`G-123456` 只取 `123456`；取件码保留连字符；分段验证码 `123-456` 去掉连字符）。
    public let code: String
    /// 在原文中的位置，界面用来高亮。分段验证码覆盖带连字符的原文。
    public let range: Range<String.Index>
    public let kind: Kind

    public init(code: String, range: Range<String.Index>, kind: Kind) {
        self.code = code
        self.range = range
        self.kind = kind
    }

    /// 找出最可能的那一个；没有关键词或附近没有合格的数字返回 nil。
    public static func detect(in text: String) -> VerificationCode? {
        Scanner(text).detect()
    }
}

// MARK: - 实现

extension VerificationCode {
    /// 关键词表。英文按整词匹配、不区分大小写。重叠时长的优先（"pickup code" 压过 "code"）。
    static let keywords: [(text: String, kind: Kind)] = [
        ("验证码", .verification), ("校验码", .verification), ("动态码", .verification),
        ("动态密码", .verification), ("确认码", .verification), ("安全码", .verification),
        ("认证码", .verification), ("授权码", .verification), ("登录码", .verification),
        ("随机码", .verification), ("交易码", .verification), ("短信码", .verification),
        ("驗證碼", .verification), ("校驗碼", .verification), ("動態碼", .verification),
        ("動態密碼", .verification), ("確認碼", .verification), ("認證碼", .verification),
        ("安全碼", .verification),
        ("verification code", .verification), ("security code", .verification), ("login code", .verification),
        ("code", .verification), ("otp", .verification), ("passcode", .verification),
        ("one-time password", .verification), ("one time password", .verification),
        ("取件码", .pickup), ("取货码", .pickup), ("提货码", .pickup), ("取餐码", .pickup),
        ("取件号", .pickup), ("提货号", .pickup), ("取餐号", .pickup), ("取件碼", .pickup),
        ("pickup code", .pickup), ("pick-up code", .pickup), ("collection code", .pickup),
    ]

    /// 数字前面出现这些词（中间只隔空白/冒号/括号）时，它是账号、金额、电话之类，不是码。
    static let prefixMarkers: [String] = [
        "尾号", "尾数", "末四位", "后四位", "末尾", "卡号", "账号", "帐号", "账户", "帐户",
        "手机号", "号码", "电话", "致电", "拨打", "热线", "客服", "金额", "余额", "支出", "收入",
        "消费", "转账", "订单号", "订单", "单号", "运单", "工号", "编号", "合计", "共计",
        "¥", "￥", "$", "rmb", "cny", "usd", "sgd", "s$", "ending in", "ending", "tel", "call",
        "no.", "#", "ref", "a/c", "acct", "card",
    ]

    /// 数字后面紧跟（最多隔一个空格）这些就是数量/金额/时间，不是码。
    static let unitSuffixes: [String] = [
        "元", "块", "角", "分", "秒", "小时", "天", "日", "月", "年", "时", "点", "条", "次", "个",
        "笔", "积分", "人", "位", "岁", "公里", "米", "克", "件", "号", "%", "％",
        "gb", "mb", "kb", "tb", "min", "yuan", "rmb", "usd", "sgd",
    ]

    /// 这些字符表示句子结束，关键词和码不能跨过它们配对。
    static let terminators: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "\n", "\r\n", "\r"]

    static let maxGapAfter = 32
    static let maxGapBefore = 24

    struct Candidate {
        var start: Int
        var end: Int
        /// 带连字符的串。一般只能当取件码，`isSplitCode` 的也能当验证码。
        var isChain: Bool
        /// 两段、每段 3–4 位的连字符串（`123-456`），不少国际服务这样写验证码。
        var isSplitCode = false
    }

    struct Keyword {
        var start: Int
        var end: Int
        var kind: Kind
    }

    struct Scanner {
        let text: String
        let chars: [Character]
        let lower: [Character]
        let indices: [String.Index]

        init(_ text: String) {
            self.text = text
            chars = Array(text)
            lower = chars.map { $0.isASCII ? Character($0.lowercased()) : $0 }
            indices = Array(text.indices) + [text.endIndex]
        }

        func detect() -> VerificationCode? {
            let kws = findKeywords()
            if kws.isEmpty { return nil }
            let cands = findCandidates()
            if cands.isEmpty { return nil }

            var best: (score: Int, cand: Candidate, kind: Kind)?
            for k in kws {
                for c in cands where !c.isChain || k.kind == .pickup || c.isSplitCode {
                    let score: Int
                    if c.start >= k.end {
                        let gap = c.start - k.end
                        guard gap <= VerificationCode.maxGapAfter, !crossesSentence(k.end, c.start) else { continue }
                        score = gap
                    } else if c.end <= k.start {
                        let gap = k.start - c.end
                        guard gap <= VerificationCode.maxGapBefore, !crossesSentence(c.end, k.start) else { continue }
                        score = gap + 3 // 码在关键词前面的写法少见一些，同等距离时让后面的赢
                    } else {
                        continue
                    }
                    if best == nil || score < best!.score
                        || (score == best!.score && c.start < best!.cand.start) {
                        best = (score, c, k.kind)
                    }
                }
            }
            guard let best else { return nil }
            let range = indices[best.cand.start]..<indices[best.cand.end]
            var code = String(text[range])
            // 复制出来要能直接粘进输入框，验证码输入框一般不接受连字符。
            if best.kind == .verification { code.removeAll { $0 == "-" } }
            return VerificationCode(code: code, range: range, kind: best.kind)
        }

        // MARK: 关键词

        func findKeywords() -> [Keyword] {
            var taken = [Bool](repeating: false, count: chars.count)
            var out: [Keyword] = []
            let sorted = VerificationCode.keywords.sorted { $0.text.count > $1.text.count }
            for (word, kind) in sorted {
                let w = Array(word)
                let asciiWord = word.unicodeScalars.allSatisfy(\.isASCII)
                guard w.count <= lower.count else { continue }
                var i = 0
                while i + w.count <= lower.count {
                    if lower[i] == w[0], Array(lower[i..<(i + w.count)]) == w,
                       !taken[i..<(i + w.count)].contains(true),
                       !asciiWord || (!isLetter(at: i - 1) && !isLetter(at: i + w.count)) {
                        out.append(Keyword(start: i, end: i + w.count, kind: kind))
                        for j in i..<(i + w.count) { taken[j] = true }
                        i += w.count
                    } else {
                        i += 1
                    }
                }
            }
            return out
        }

        // MARK: 候选数字

        func findCandidates() -> [Candidate] {
            var out: [Candidate] = []
            var i = 0
            let n = chars.count
            while i < n {
                guard isDigit(at: i), !isDigit(at: i - 1) else {
                    i += 1
                    continue
                }
                var j = i
                while isDigit(at: j) { j += 1 }

                // 继续往后吃 `-数字` 组成连字符串。
                var k = j
                var groups = [j - i]
                while k + 1 < n, chars[k] == "-", isDigit(at: k + 1) {
                    var m = k + 1
                    while isDigit(at: m) { m += 1 }
                    groups.append(m - k - 1)
                    k = m
                }

                if groups.count == 1 {
                    if (4...8).contains(j - i), isValid(start: i, end: j) {
                        out.append(Candidate(start: i, end: j, isChain: false))
                    }
                } else {
                    let total = groups.reduce(0, +)
                    if (4...14).contains(total), groups.allSatisfy({ $0 <= 6 }), isValid(start: i, end: k) {
                        let split = groups.count == 2 && groups.allSatisfy({ (3...4).contains($0) })
                            && !looksLikeTimeRange(i, groups)
                        out.append(Candidate(start: i, end: k, isChain: true, isSplitCode: split))
                    }
                }
                i = k
            }
            return out
        }

        /// `0900-1800` 这种营业时间段：两段都是合法的 HHMM。
        func looksLikeTimeRange(_ start: Int, _ groups: [Int]) -> Bool {
            guard groups == [4, 4] else { return false }
            func hhmm(_ at: Int) -> Bool {
                guard let h = Int(String(chars[at..<(at + 2)])), let m = Int(String(chars[(at + 2)..<(at + 4)]))
                else { return false }
                return h <= 24 && m <= 59
            }
            return hhmm(start) && hhmm(start + 5)
        }

        /// 检查 [start, end) 这段数字的上下文，排除金额、时间、尾号等。
        func isValid(start: Int, end: Int) -> Bool {
            let numberGlue: Set<Character> = [".", ",", ":", "：", "/", "，"]
            // 前一个字符
            if start > 0 {
                let p = chars[start - 1]
                if numberGlue.contains(p), isDigit(at: start - 2) { return false }
                if isLetter(at: start - 1) { return false }
                if p == "-", !isLetter(at: start - 2) { return false }
            }
            // 后一个字符
            if end < chars.count {
                let q = chars[end]
                if [".", ",", ":", "：", "/"].contains(q), isDigit(at: end + 1) { return false }
                if q == "-", isDigit(at: end + 1) { return false }
                if isLetter(at: end) { return false }
            }
            if hasUnitSuffix(at: end) { return false }
            if hasPrefixMarker(before: start) { return false }
            return true
        }

        func hasUnitSuffix(at end: Int) -> Bool {
            var p = end
            if p < lower.count, lower[p] == " " { p += 1 }
            for u in VerificationCode.unitSuffixes {
                let w = Array(u)
                guard p + w.count <= lower.count, Array(lower[p..<(p + w.count)]) == w else { continue }
                // 英文单位要整词：`1234 min` 是，`1234 mins` 也算，`1234 minute` 也算；但 `1234 gbp` 不算 gb。
                if u.first?.isLetter == true, u.unicodeScalars.allSatisfy(\.isASCII) {
                    if u == "min" { return true }
                    if isLetter(at: p + w.count) { continue }
                }
                return true
            }
            return false
        }

        func hasPrefixMarker(before start: Int) -> Bool {
            let skippable: Set<Character> = [" ", ":", "：", "(", "（", "\u{3000}"]
            var e = start
            var skipped = 0
            while e > 0, skippable.contains(chars[e - 1]), skipped < 3 {
                e -= 1
                skipped += 1
            }
            for m in VerificationCode.prefixMarkers {
                let w = Array(m)
                guard e - w.count >= 0, Array(lower[(e - w.count)..<e]) == w else { continue }
                if m.unicodeScalars.allSatisfy(\.isASCII), m.first?.isLetter == true, isLetter(at: e - w.count - 1) {
                    continue
                }
                return true
            }
            return false
        }

        /// [from, to) 之间有没有句子结束符。英文句号只在后面跟空白时才算（避免把小数点当句号）。
        func crossesSentence(_ from: Int, _ to: Int) -> Bool {
            guard from < to else { return false }
            for i in from..<to {
                let c = chars[i]
                if VerificationCode.terminators.contains(c) { return true }
                if c == ".", i + 1 < chars.count, chars[i + 1].isWhitespace { return true }
            }
            return false
        }

        func isDigit(at i: Int) -> Bool {
            guard i >= 0, i < chars.count, let a = chars[i].asciiValue else { return false }
            return a >= 48 && a <= 57
        }

        func isLetter(at i: Int) -> Bool {
            guard i >= 0, i < chars.count, let a = chars[i].asciiValue else { return false }
            return (a >= 65 && a <= 90) || (a >= 97 && a <= 122)
        }
    }
}
