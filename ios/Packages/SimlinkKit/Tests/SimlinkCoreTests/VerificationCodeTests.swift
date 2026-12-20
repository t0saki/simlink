import Testing
@testable import SimlinkCore

@Suite("VerificationCode")
struct VerificationCodeTests {
    struct Case: CustomTestStringConvertible, Sendable {
        var text: String
        var code: String?
        var kind: VerificationCode.Kind = .verification

        var testDescription: String { "\(code ?? "nil") ← \(text.prefix(30))" }
    }

    /// mock-gateway 种子数据里的每一条短信。
    static let seeds: [Case] = [
        Case(text: "到新加坡那边还习惯吗？", code: nil),
        Case(text: "挺好的，这两天一直下雨，不算热。", code: nil),
        Case(text: "家里宽带师傅说周三上午来换光猫，我在家等他。你那台小机器要不要先关掉？", code: nil),
        Case(text: "不用关，换完重新插上电就行。", code: nil),
        Case(text: "好👌", code: nil),
        Case(text: "周末回来吗？老地方吃个饭", code: nil),
        Case(text: "这周回不去，下个月初吧", code: nil),
        Case(text: "到时候提前跟你说", code: nil),
        Case(text: "【工商银行】您尾号8888的借记卡12月18日21:03支出（消费）128.50元，余额10,234.56元。", code: nil),
        Case(text: "【工商银行】验证码 482913，您正在登录手机银行，5分钟内有效。请勿向任何人泄露。", code: "482913"),
        Case(text: "【中国移动】尊敬的客户，您好！您本月套餐使用情况如下：国内通用流量已使用5.21GB，剩余14.79GB；"
             + "国内通话已使用36分钟，剩余164分钟；短信已使用12条。以上数据统计截至12月19日24时，可能存在延迟，"
             + "具体以月结账单为准。如需查询更多信息，请登录中国移动APP，或回复“CXLL”查询流量、回复“CXYE”查询余额。"
             + "感谢您的使用，祝您生活愉快！", code: nil),
        Case(text: "【中国移动】尊敬的客户，您当前话费余额 38.60 元，套餐内剩余流量 12.3GB。", code: nil),
        Case(text: "【菜鸟驿站】您的包裹已到小区北门驿站，取件码 3-2-1047，请于今日21:00前领取。", code: "3-2-1047", kind: .pickup),
        Case(text: "【支付宝】验证码 7391，用于身份验证，请勿泄露。", code: "7391"),
        Case(text: "Your Apple Account code is: 640271. Don't share it with anyone.", code: "640271"),
        Case(text: "你好，顺丰快递，门口没人，东西放门卫了。", code: nil),
    ]

    static let positives: [Case] = [
        Case(text: "482913 是您的验证码，请勿告诉他人", code: "482913"),
        Case(text: "482913（动态验证码），10分钟内有效", code: "482913"),
        Case(text: "您的验证码是：123456，5分钟内有效", code: "123456"),
        Case(text: "【京东】验证码：654321。请勿泄露", code: "654321"),
        Case(text: "【某银行】您的校验码为4321", code: "4321"),
        Case(text: "动态码123456，请勿泄露", code: "123456"),
        Case(text: "您的动态密码为 778899，请于5分钟内输入", code: "778899"),
        Case(text: "确认码 55667788（8位）", code: "55667788"),
        Case(text: "【招商银行】您尾号1234的信用卡正在消费，金额128.00元，验证码654321，请勿泄露", code: "654321"),
        Case(text: "验证码654321，您尾号1234的卡正在进行网上支付", code: "654321"),
        Case(text: "【某某】您的验证码为 123456（10分钟内有效），如非本人操作请致电95588", code: "123456"),
        Case(text: "2026年12月18日21:03 验证码 4821，勿告诉他人", code: "4821"),
        Case(text: "Your verification code is 123456", code: "123456"),
        Case(text: "G-123456 is your Google verification code.", code: "123456"),
        Case(text: "Your OTP is 98765432. Valid for 5 mins.", code: "98765432"),
        Case(text: "Use OTP 246810 to log in. Do not share.", code: "246810"),
        Case(text: "CODE: 1234", code: "1234"),
        Case(text: "Your passcode: 908172", code: "908172"),
        Case(text: "【Steam】您的驗證碼為 13579", code: "13579"),
        Case(text: "【丰巢】凭取件码 86297135 至XX小区北门丰巢柜取件", code: "86297135", kind: .pickup),
        Case(text: "【顺丰速运】快件已到达驿站，取件码12-3-4567，地址：XX路1号", code: "12-3-4567", kind: .pickup),
        Case(text: "【美团】您的取餐号 0832 已可取餐", code: "0832", kind: .pickup),
        Case(text: "Your pickup code is 5521 at Locker A", code: "5521", kind: .pickup),
        // 分段验证码：复制时去掉连字符。
        Case(text: "Your WhatsApp code: 123-456. Don't share this code", code: "123456"),
        Case(text: "Telegram code 1234-5678", code: "12345678"),
        Case(text: "验证码 482-913，5分钟内有效", code: "482913"),
        // 取件码关键词下两段的串仍按取件码原样保留。
        Case(text: "取件码 12-3456", code: "12-3456", kind: .pickup),
    ]

    static let negatives: [Case] = [
        Case(text: "您尾号8888的借记卡支出128.50元", code: nil),
        Case(text: "验证码已发送，请查收", code: nil),
        Case(text: "请勿将验证码告知他人。客服电话 95588", code: nil),
        Case(text: "验证码已发送至 13800138000", code: nil),
        Case(text: "验证码用于支付 1288.00 元", code: nil),
        Case(text: "验证码将于2026-12-20过期", code: nil),
        Case(text: "验证码 21:03 后失效", code: nil),
        Case(text: "验证码套餐剩余流量 1024MB", code: nil),
        Case(text: "验证码套餐剩余流量 1024 MB", code: nil),
        Case(text: "验证码服务已开通，费用 2000元", code: nil),
        Case(text: "验证码请勿泄露，订单12345678已发货", code: nil),
        Case(text: "Scan the barcode 12345678 at checkout", code: nil),
        Case(text: "Code sent to card ending 4321", code: nil),
        Case(text: "您的登录验证码：AB12", code: nil),
        Case(text: "验证码是 ¥1234", code: nil),
        Case(text: "取件码请在APP查看。快递员电话 400-820-8820", code: nil),
        Case(text: "1234 5678 9012", code: nil),
        // 带连字符的日期、电话、时间段不是分段验证码。
        Case(text: "验证码将于 2026-12-20 过期", code: nil),
        Case(text: "Your code expires 2026-12", code: nil),
        Case(text: "验证码问题请致电 400-820-8820", code: nil),
        Case(text: "验证码服务时间 0900-1800", code: nil),
        Case(text: "Code: 12-3456", code: nil),
        Case(text: "验证码已发送至 138-0013-8000", code: nil),
    ]

    @Test(arguments: seeds + positives + negatives)
    func detect(_ c: Case) throws {
        let found = VerificationCode.detect(in: c.text)
        #expect(found?.code == c.code)
        if let found, c.code != nil {
            #expect(found.kind == c.kind)
            // range 必须精确指向原文里的那段；分段验证码的 range 覆盖带连字符的原文。
            let original = String(c.text[found.range])
            #expect((found.kind == .verification ? original.filter { $0 != "-" } : original) == found.code)
        }
    }

    @Test func rangeIsUsableForHighlighting() throws {
        let text = "【工商银行】验证码 482913，您正在登录"
        let v = try #require(VerificationCode.detect(in: text))
        #expect(text.distance(from: text.startIndex, to: v.range.lowerBound) == 10)
        #expect(text[v.range] == "482913")
    }

    @Test func alphanumericPrefixKeepsDigitsOnly() throws {
        let text = "G-123456 is your Google verification code."
        let v = try #require(VerificationCode.detect(in: text))
        #expect(text[v.range] == "123456")
        #expect(text[..<v.range.lowerBound] == "G-")
    }

    @Test func emojiBeforeCodeDoesNotBreakIndices() throws {
        let text = "👨‍👩‍👧 验证码 2468"
        let v = try #require(VerificationCode.detect(in: text))
        #expect(text[v.range] == "2468")
    }

    @Test func splitCodeRangeCoversHyphenatedText() throws {
        let text = "Your WhatsApp code: 123-456. Don't share this code"
        let v = try #require(VerificationCode.detect(in: text))
        #expect(v.code == "123456")
        #expect(text[v.range] == "123-456")
    }

    @Test func nearestCodeWins() throws {
        let v = try #require(VerificationCode.detect(in: "验证码 112233，备用验证码 445566"))
        #expect(v.code == "112233")
    }
}
