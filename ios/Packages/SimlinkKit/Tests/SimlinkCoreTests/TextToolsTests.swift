import Testing
@testable import SimlinkCore

@Suite("EmergencyNumbers")
struct EmergencyNumbersTests {
    @Test(arguments: [
        "110", "119", "120", "122", "112", "911", "999", "995", "12110", "12395", "12119",
        " 110 ", "+86110", "+86 110", "+86-120", "0086119", "0086 122", "1-1-0", "(119)", "1 1 0",
        // 长途冠字 0 + 区号 + 110/119/120/122：按该编号计划，手机这样拨会接到当地紧急中心。
        "021110", "010-110", "0755120", "0755 119", "(021) 122", "0571-110",
        // +86 后直接跟区号。
        "+86 21 119", "+8621110", "+86 10 110", "+86 755 120", "0086 21 110", "+86 021 110",
        // 全角。
        "１１０", "＋８６ １２０", "０２１－１１０",
    ])
    func emergency(_ n: String) {
        #expect(EmergencyNumbers.isEmergency(n))
    }

    @Test(arguments: [
        "", "10086", "95588", "+8613800138000", "1100", "0110", "11", "+1 911 555 0100", "+65 999",
        "Apple", "+8611O", "+1110", "+65 993",
        // 普通号码里含 110/120 不能误拦。
        "0755 1101234", "07551101234", "13800110120", "+8613800110120", "021 5888 1100", "21110",
        "+86 21 5888 1110", "+1 212 110", "+44 20 119", "0110120", "+86 1110",
        // 已从表里删掉。
        "000", "08", "118", "993",
    ])
    func notEmergency(_ n: String) {
        #expect(!EmergencyNumbers.isEmergency(n))
        #expect(EmergencyNumbers.kind(n) == nil)
    }

    @Test(arguments: [
        ("110", EmergencyNumbers.Kind.domestic), ("12395", .domestic), ("+86 120", .domestic), ("021-110", .domestic),
        ("+86 755 119", .domestic), ("１２２", .domestic),
        ("999", .foreign), ("995", .foreign), ("112", .foreign), ("911", .foreign), ("+86 112", .foreign),
    ])
    func kind(_ n: String, expected: EmergencyNumbers.Kind) {
        #expect(EmergencyNumbers.kind(n) == expected)
    }
}

@Suite("SMSSegments")
struct SMSSegmentsTests {
    struct Case: CustomTestStringConvertible, Sendable {
        var name: String
        var text: String
        var encoding: SMSSegments.Encoding
        var characters: Int
        var segments: Int
        var testDescription: String { name }
    }

    static let cases: [Case] = [
        Case(name: "空", text: "", encoding: .gsm7, characters: 0, segments: 0),
        Case(name: "ASCII", text: "hello", encoding: .gsm7, characters: 5, segments: 1),
        Case(name: "GSM 160", text: String(repeating: "a", count: 160), encoding: .gsm7, characters: 160, segments: 1),
        Case(name: "GSM 161", text: String(repeating: "a", count: 161), encoding: .gsm7, characters: 161, segments: 2),
        Case(name: "GSM 306", text: String(repeating: "a", count: 306), encoding: .gsm7, characters: 306, segments: 2),
        Case(name: "GSM 307", text: String(repeating: "a", count: 307), encoding: .gsm7, characters: 307, segments: 3),
        Case(name: "扩展字符占 2", text: "€", encoding: .gsm7, characters: 2, segments: 1),
        Case(name: "扩展字符 80 个 = 160", text: String(repeating: "€", count: 80), encoding: .gsm7, characters: 160, segments: 1),
        Case(name: "扩展字符不跨条", text: "a" + String(repeating: "{", count: 80), encoding: .gsm7, characters: 161, segments: 2),
        Case(name: "扩展字符跨条边界", text: String(repeating: "a", count: 152) + "^" + String(repeating: "a", count: 10),
             encoding: .gsm7, characters: 164, segments: 2),
        Case(name: "GSM 特殊字母", text: "Ünïcödé? no: Üñ ä ö ¿¡ £ ¥ è é", encoding: .ucs2, characters: 30, segments: 1),
        Case(name: "GSM 希腊字母和符号", text: "ΔΦΓΛΩΠΨΣΘΞ@£$¥èéùìòÇØøÅåÆæßÉ§", encoding: .gsm7, characters: 29, segments: 1),
        Case(name: "换行算一个", text: "a\nb\r\nc", encoding: .gsm7, characters: 6, segments: 1),
        Case(name: "中文", text: "你好", encoding: .ucs2, characters: 2, segments: 1),
        Case(name: "中文 70", text: String(repeating: "中", count: 70), encoding: .ucs2, characters: 70, segments: 1),
        Case(name: "中文 71", text: String(repeating: "中", count: 71), encoding: .ucs2, characters: 71, segments: 2),
        Case(name: "中文 134", text: String(repeating: "中", count: 134), encoding: .ucs2, characters: 134, segments: 2),
        Case(name: "中文 135", text: String(repeating: "中", count: 135), encoding: .ucs2, characters: 135, segments: 3),
        Case(name: "emoji 占 2", text: "😀", encoding: .ucs2, characters: 2, segments: 1),
        Case(name: "emoji 35 个 = 70", text: String(repeating: "😀", count: 35), encoding: .ucs2, characters: 70, segments: 1),
        Case(name: "emoji 代理对不拆", text: String(repeating: "😀", count: 36), encoding: .ucs2, characters: 72, segments: 2),
        Case(name: "混一个中文就整条 UCS-2", text: String(repeating: "a", count: 69) + "中", encoding: .ucs2, characters: 70, segments: 1),
        Case(name: "小写 ç 不在 GSM 基本集", text: "ç", encoding: .ucs2, characters: 1, segments: 1),
    ]

    @Test(arguments: cases)
    func estimate(_ c: Case) {
        let r = SMSSegments.estimate(c.text)
        #expect(r.encoding == c.encoding)
        #expect(r.characters == c.characters)
        #expect(r.segments == c.segments)
    }
}

@Suite("Peer")
struct PeerTests {
    init() {
        // 断言按中文原文写：固定成简体中文，不受跑测试那台机器的语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    struct Case: CustomTestStringConvertible, Sendable {
        var id: String
        var kind: Peer.Kind
        var display: String
        var callable: Bool
        var textable: Bool
        var national: String?
        var testDescription: String { "'\(id)'" }
    }

    static let cases: [Case] = [
        // mock 种子里出现的号码
        Case(id: "+8613800138000", kind: .mobile, display: "138 0013 8000", callable: true, textable: true, national: "13800138000"),
        Case(id: "+8613912345678", kind: .mobile, display: "139 1234 5678", callable: true, textable: true, national: "13912345678"),
        Case(id: "+8615600001234", kind: .mobile, display: "156 0000 1234", callable: true, textable: true, national: "15600001234"),
        Case(id: "+862158881234", kind: .landline, display: "021 5888 1234", callable: true, textable: false, national: "2158881234"),
        Case(id: "95588", kind: .shortCode, display: "95588", callable: true, textable: true, national: "95588"),
        Case(id: "10086", kind: .shortCode, display: "10086", callable: true, textable: true, national: "10086"),
        Case(id: "106575001234567", kind: .smsChannel, display: "106575001234567", callable: false, textable: true, national: "106575001234567"),
        Case(id: "1069070069", kind: .smsChannel, display: "1069070069", callable: false, textable: true, national: "1069070069"),
        Case(id: "Apple", kind: .alphanumeric, display: "Apple", callable: false, textable: false, national: nil),
        Case(id: "", kind: .hidden, display: "未知号码", callable: false, textable: false, national: nil),
        // 其他
        Case(id: "13800138000", kind: .mobile, display: "138 0013 8000", callable: true, textable: true, national: "13800138000"),
        Case(id: " +8613800138000 ", kind: .mobile, display: "138 0013 8000", callable: true, textable: true, national: "13800138000"),
        Case(id: "+86 10086", kind: .shortCode, display: "+86 10086", callable: true, textable: true, national: "10086"),
        Case(id: "12306", kind: .shortCode, display: "12306", callable: true, textable: true, national: "12306"),
        Case(id: "4008123123", kind: .landline, display: "400 812 3123", callable: true, textable: false, national: "4008123123"),
        // 400/800 带国家码也不补长途冠字 0。
        Case(id: "+864008123123", kind: .landline, display: "400 812 3123", callable: true, textable: false, national: "4008123123"),
        Case(id: "+868008123123", kind: .landline, display: "800 812 3123", callable: true, textable: false, national: "8008123123"),
        // 全角号码也能认出来。
        Case(id: "１３８００１３８０００", kind: .mobile, display: "138 0013 8000", callable: true, textable: true, national: "13800138000"),
        // +86 后多写的长途冠字 0。
        Case(id: "+86013800138000", kind: .mobile, display: "138 0013 8000", callable: true, textable: true, national: "013800138000"),
        Case(id: "+8601062345678", kind: .landline, display: "010 6234 5678", callable: true, textable: false, national: "01062345678"),
        Case(id: "+6591234567", kind: .international, display: "+65 9123 4567", callable: true, textable: true, national: nil),
        Case(id: " +14155550100 ", kind: .international, display: "+1 415 555 0100", callable: true, textable: true, national: nil),
        // +86 / 长途冠字 0 下的 10 6xxx 是北京固话，不是通道号；不带前缀的才是通道号。
        Case(id: "+861062345678", kind: .landline, display: "010 6234 5678", callable: true, textable: false, national: "1062345678"),
        Case(id: "01062345678", kind: .landline, display: "010 6234 5678", callable: true, textable: false, national: "01062345678"),
        Case(id: "1062345678", kind: .smsChannel, display: "1062345678", callable: false, textable: true, national: "1062345678"),
        Case(id: "+86106575001234567", kind: .landline, display: "0106575001234567", callable: true, textable: false, national: "106575001234567"),
        Case(id: "02158881234", kind: .landline, display: "021 5888 1234", callable: true, textable: false, national: "02158881234"),
        Case(id: "013800138000", kind: .mobile, display: "138 0013 8000", callable: true, textable: true, national: "013800138000"),
        Case(id: "008613800138000", kind: .mobile, display: "138 0013 8000", callable: true, textable: true, national: "13800138000"),
        Case(id: "006591234567", kind: .international, display: "006591234567", callable: true, textable: true, national: nil),
        Case(id: "000", kind: .shortCode, display: "000", callable: true, textable: true, national: "000"),
        Case(id: "10690700690", kind: .smsChannel, display: "10690700690", callable: false, textable: true, national: "10690700690"),
        Case(id: "anonymous", kind: .hidden, display: "未知号码", callable: false, textable: false, national: nil),
        Case(id: "Unknown", kind: .hidden, display: "未知号码", callable: false, textable: false, national: nil),
        Case(id: "  ", kind: .hidden, display: "未知号码", callable: false, textable: false, national: nil),
        Case(id: "+8675588881234", kind: .landline, display: "0755 8888 1234", callable: true, textable: false, national: "75588881234"),
        Case(id: "+865718881234", kind: .landline, display: "0571 888 1234", callable: true, textable: false, national: "5718881234"),
        Case(id: "+85291234567", kind: .international, display: "+852 9123 4567", callable: true, textable: true, national: nil),
        Case(id: "+447700900123", kind: .international, display: "+447700900123", callable: true, textable: true, national: nil),
        Case(id: "JD-Mall", kind: .alphanumeric, display: "JD-Mall", callable: false, textable: false, national: nil),
    ]

    @Test(arguments: cases)
    func classify(_ c: Case) {
        let p = Peer(c.id)
        #expect(p.kind == c.kind)
        #expect(p.displayNumber == c.display)
        #expect(p.isCallable == c.callable)
        #expect(p.isTextable == c.textable)
        #expect(p.nationalDigits == c.national)
    }
}

@Suite("LogRedaction")
struct LogRedactionTests {
    @Test func keepsLastFourOnly() {
        #expect(LogRedaction.number("+8613800138000") == "…8000")
        #expect(LogRedaction.number("") == "<hidden>")
        #expect(LogRedaction.number("110") == "…110")
    }
}
