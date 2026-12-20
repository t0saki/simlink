import XCTest

/// 去电前置检查"只提示、可坚持"的真实点按验证。
///
/// 前提同 `CrossFeatureUITests`：本机 mock 网关在 `SIMLINK_MOCK_URL`（默认 http://127.0.0.1:8800）运行，
/// 且没有开 `--block-emergency`。
@MainActor
final class CallStartIssueUITests: XCTestCase {
    private var app: XCUIApplication!

    private static var mockURL: URL {
        URL(string: ProcessInfo.processInfo.environment["SIMLINK_MOCK_URL"] ?? "http://127.0.0.1:8800")!
    }

    private static var pairLink: String {
        let encoded = Data(mockURL.absoluteString.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "simlink://pair?u=\(encoded)&c=mock-pair-code"
    }

    override func setUp() async throws {
        continueAfterFailure = false
        try await Self.admin("/admin/reset")
        app = XCUIApplication()
        app.launchArguments = ["-pairLink", Self.pairLink, "-enableDebugLinks", "YES", "-skipNotificationPrompt", "YES"]
            // 控件按中文标签找：固定界面语言和地区，不受模拟器语言影响。
            + ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        // Duo 外屏上 tab 栏在侧边，不一定是 tabBars，按按钮找。
        XCTAssertTrue(app.buttons["电话"].firstMatch.waitForExistence(timeout: 10), "没有进入主界面")
        try await Task.sleep(for: .seconds(2))
    }

    /// 拨 110 → 说明里有三个选择 → "经网关拨打" → 通话照常建立。
    func testEmergencyNumberCanBeDialedThroughGateway() throws {
        dialOnKeypad("110")
        let alert = app.alerts["紧急号码"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "没有弹出紧急号码说明")
        XCTAssertTrue(alert.buttons["用系统电话拨打"].exists)
        XCTAssertTrue(alert.buttons["取消"].exists)
        alert.buttons["经网关拨打"].tap()

        let hangUp = app.buttons["挂断"]
        XCTAssertTrue(hangUp.waitForExistence(timeout: 5), "坚持后没有出现通话界面")
        // mock 4 秒后接通。
        let status = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "状态", "通话中")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 10), "通话没有接通")
        hangUp.tap()
        XCTAssertTrue(hangUp.waitForNonExistence(timeout: 6))
    }

    /// 模块离线 → 说明 + "仍然呼叫" → 照常去拨，结束原因是网关的实际返回。
    func testModemOfflineCanBeOverridden() async throws {
        try await Self.admin("/admin/modem", #"{"online":false}"#)
        // 等 status 事件落到 app 的缓存里。
        try await Task.sleep(for: .seconds(1))
        dialOnKeypad("13912345678")
        let alert = app.alerts["模块不在线"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "没有弹出模块不在线的说明")
        XCTAssertTrue(alert.buttons["取消"].exists)
        alert.buttons["仍然呼叫"].tap()

        let failure = app.staticTexts["呼叫失败：模块不在线"]
        XCTAssertTrue(failure.waitForExistence(timeout: 8), "没有显示网关返回的失败原因")
    }

    /// 几项同时不满足：确认一项后接着弹下一项，全部确认后才去拨。
    func testChainedOverrides() async throws {
        try await Self.admin("/admin/modem", #"{"online":false}"#)
        try await Task.sleep(for: .seconds(1))
        dialOnKeypad("110")
        let emergency = app.alerts["紧急号码"]
        XCTAssertTrue(emergency.waitForExistence(timeout: 5))
        emergency.buttons["经网关拨打"].tap()

        let offline = app.alerts["模块不在线"]
        XCTAssertTrue(offline.waitForExistence(timeout: 5), "确认紧急号码后没有接着提示模块不在线")
        offline.buttons["仍然呼叫"].tap()
        XCTAssertTrue(app.staticTexts["呼叫失败：模块不在线"].waitForExistence(timeout: 8))
    }

    private func dialOnKeypad(_ number: String) {
        app.buttons["电话"].firstMatch.tap()
        app.buttons["拨号盘"].tap()
        for digit in number {
            app.buttons[String(digit)].firstMatch.tap()
        }
        app.buttons["呼叫"].firstMatch.tap()
    }

    private static func admin(_ path: String, _ body: String = "{}") async throws {
        var request = URLRequest(url: mockURL.appending(path: path))
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        _ = try await URLSession.shared.data(for: request)
    }
}
