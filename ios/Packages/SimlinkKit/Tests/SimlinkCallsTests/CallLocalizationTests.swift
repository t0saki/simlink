import Foundation
import Testing
@testable import SimlinkCalls

/// 英文文案抽样。中文的断言散在各个用例里（那些 suite 固定成简体中文）。
@Suite("通话文案（英文）")
struct CallLocalizationTests {
    @Test("结束原因、阶段")
    func phases() {
        #expect(CallEndReason.remoteBusy.displayText(in: .english) == "Busy")
        #expect(CallEndReason.noAnswer.displayText(in: .english) == "No Answer")
        #expect(CallEndReason.missed.displayText(in: .english) == "Missed Call")
        #expect(CallEndReason.failed("").displayText(in: .english) == "Call Failed")
        #expect(CallEndReason.failed("Modem offline").displayText(in: .english) == "Call Failed: Modem offline")
        #expect(CallPhase.incomingRinging.displayText(in: .english) == "Incoming")
        #expect(CallPhase.dialing.displayText(in: .english) == "Calling…")
        #expect(CallPhase.ended(.declined).displayText(in: .english) == "Declined")
        #expect(CallPhase.ended(.declined).displayText(in: .simplifiedChinese) == "已拒接")
    }

    @Test("失败原因：错误类别、认识的错误码；不认识的码只给状态码，不带服务端原文")
    func failureDetails() {
        #expect(readableDescription(of: GatewayError.transport("x"), in: .english) == "Network connection failed")
        #expect(readableDescription(of: GatewayError.modemOffline, in: .english) == "Modem offline")
        #expect(readableDescription(of: CancellationError(), in: .english) == "Operation canceled")
        #expect(readableDescription(
            of: GatewayError.server(status: 403, code: "emergency_blocked", message: "紧急号码"), in: .english)
            == "The gateway doesn't allow emergency calls")
        #expect(readableDescription(
            of: GatewayError.server(status: 403, code: "emergency_blocked", message: "x"), in: .simplifiedChinese)
            == "网关不允许拨打紧急号码")
        #expect(readableDescription(
            of: GatewayError.server(status: 500, code: "x", message: "+8613800138000"), in: .english)
            == "Gateway error (500)")
    }

    @Test("拼进原因里的句子：英文语序")
    func composedReasons() {
        let detail = readableDescription(of: GatewayError.busy, in: .english)
        #expect(localized("无法连接语音服务（\(detail)）", in: .english) == "Couldn't connect to the voice service (Modem busy)")
        #expect(localized("接听失败（\(detail)）", in: .english) == "Couldn't accept the call (Modem busy)")
        #expect(localized("来电推送无法识别", in: .english) == "Unrecognized incoming call notification")
    }
}
