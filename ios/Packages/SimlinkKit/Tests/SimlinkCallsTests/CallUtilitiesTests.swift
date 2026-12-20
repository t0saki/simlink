import Foundation
import Testing
@testable import SimlinkCalls

@Suite("小工具")
struct CallUtilitiesTests {
    init() {
        // 断言按中文原文写：固定成简体中文，不受跑测试那台机器的语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    @Test("通话时长格式", arguments: [
        (0.0, "0:00"),
        (5.9, "0:05"),
        (65, "1:05"),
        (599, "9:59"),
        (3600, "1:00:00"),
        (3725, "1:02:05"),
        (-3, "0:00"),
        (.infinity, "0:00"),
        (.nan, "0:00"),
    ])
    func duration(seconds: TimeInterval, expected: String) {
        #expect(CallDurationFormat.string(from: seconds) == expected)
    }

    @Test("紧急号码：用的是 SimlinkCore 那张表")
    func emergency() {
        for number in ["110", "120", "119", "122", "112", "999", "995", "911", "12119", "+86 110", "+86120", " 110 "] {
            #expect(EmergencyNumbers.isEmergency(number), "\(number)")
        }
        for number in ["10086", "1100", "+8613800138000", "95588", "", "Apple", "+1110", "993", "000"] {
            #expect(!EmergencyNumbers.isEmergency(number), "\(number)")
        }
    }

    @Test("紧急号码交给系统电话时只留裸号码", arguments: [
        ("+86 120", "120"), ("0086110", "110"), ("+86110", "110"), ("110", "110"), (" 1 1 9 ", "119"),
        ("021-110", "110"), ("0755 120", "120"), ("+86 21 110", "110"), ("１２０", "120"), ("999", "999"),
        ("+86 12395", "12395"),
    ])
    func emergencyCanonical(input: String, expected: String) {
        #expect(EmergencyNumbers.canonical(input) == expected)
    }

    @Test("裸紧急号码与判定一致：不是紧急号码就是 nil")
    func emergencyCanonicalMatchesIsEmergency() {
        let samples = ["10086", "1100", "+8613800138000", "95588", "", "Apple", "+1110", "02158881234",
                       "110", "+86 120", "021110", "0086 0755 119", "911", "+65 999"]
        for number in samples {
            #expect((EmergencyNumbers.canonical(number) != nil) == EmergencyNumbers.isEmergency(number), "\(number)")
        }
    }

    @Test("拨号盘粘贴只取第一个号码", arguments: [
        ("021-58881234 转 8001", "02158881234"),
        ("13800138000 / 13900139000", "13800138000"),
        ("2026-12-20 联系 13800138000", "13800138000"),
        ("13800138000，13900139000", "13800138000"),
        ("13800138000; 13900139000", "13800138000"),
        ("13800138000、13900139000", "13800138000"),
        ("13800138000\n13900139000", "13800138000"),
        ("021-58881234 ext. 12", "02158881234"),
        ("021-58881234 EXT 12", "02158881234"),
        ("021-58881234#8001", "02158881234"),
        ("text: 138 0013 8000", "13800138000"),
        ("(021) 5888.1234", "02158881234"),
        ("+86 138-0013-8000", "+8613800138000"),
        ("１３８ ００１３ ８０００", "13800138000"),
        ("＋８６ １３８００１３８０００", "+8613800138000"),
        ("*#06#", "*#06#"),
        ("95588", "95588"),
        ("电话：10086", "10086"),
        ("没有号码", ""),
        ("", ""),
    ])
    func dialPaste(input: String, expected: String) {
        #expect(DialInput.firstNumber(in: input) == expected)
    }

    @Test("DTMF 校验")
    func dtmf() {
        #expect(DTMF.isValid("0123456789*#"))
        for invalid in ["", "A", "D", " ", "1 2", "+", "１", "p"] {
            #expect(!DTMF.isValid(invalid), "\(invalid)")
        }
    }

    @Test("结束原因和阶段的文案")
    func displayText() {
        #expect(CallEndReason.remoteBusy.displayText == "对方忙")
        #expect(CallEndReason.failed("网络连接失败").displayText == "呼叫失败：网络连接失败")
        #expect(CallEndReason.failed("").displayText == "呼叫失败")
        #expect(CallPhase.ended(.declined).displayText == "已拒接")
        #expect(CallPhase.connecting.displayText == "正在接通…")
        #expect(CallEndReason.declined.isLocallyInitiated)
        #expect(!CallEndReason.missed.isLocallyInitiated)
    }

    @Test("session 时长：未接通为 nil，已结束按结束时间")
    func sessionDuration() {
        let start = Date(timeIntervalSince1970: 1000)
        var session = CallSession(id: "c", peer: "10086", direction: .outgoing, phase: .dialing, startedAt: start)
        #expect(session.duration(at: start.addingTimeInterval(10)) == nil)
        session.connectedAt = start.addingTimeInterval(2)
        #expect(session.duration(at: start.addingTimeInterval(10)) == 8)
        session.endedAt = start.addingTimeInterval(5)
        #expect(session.duration(at: start.addingTimeInterval(100)) == 3)
    }

    @Test("错误描述不带服务端原文")
    func errorDescription() {
        #expect(readableDescription(of: GatewayError.server(status: 500, code: "x", message: "+8613800138000")) == "网关返回错误（500）")
        #expect(readableDescription(of: GatewayError.transport("host unreachable")) == "网络连接失败")
    }
}
