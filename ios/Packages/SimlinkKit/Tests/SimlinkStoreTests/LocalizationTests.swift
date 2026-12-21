import Foundation
import Testing
@testable import SimlinkStore

/// 英文文案抽样。中文的断言见 `MessageServiceTests`（固定成简体中文）。
@Suite("发送失败原因（英文）")
struct StoreLocalizationTests {
    @Test(arguments: [
        (GatewayError.modemOffline, "The modem is offline"),
        (GatewayError.transport("timed out"), "Can't reach the gateway; check your network"),
        (GatewayError.server(status: 400, code: "too_long", message: "短信超过 1000 字"), "The text message is too long"),
        (GatewayError.server(status: 422, code: "bad_number", message: "号码格式不对"), "号码格式不对"),
        (GatewayError.server(status: 502, code: "bad_gateway", message: ""), "Gateway error (502)"),
    ])
    func failureReason(error: GatewayError, reason: String) {
        #expect(MessageService.failureReason(for: error, in: .english) == reason)
    }

    @Test("排队太久不再自动续传的提示")
    func queuedTooLong() {
        #expect(MessageService.queuedTooLongReason(in: .english) == "Queued too long; it may already have been sent. Resend if needed")
    }

    @Test("认识的错误码不用服务端写的 message")
    func knownCodeIgnoresServerMessage() {
        let error = GatewayError.server(status: 400, code: "too_long", message: "短信超过 1000 字")
        #expect(MessageService.failureReason(for: error, in: .simplifiedChinese) == "短信太长")
    }
}
