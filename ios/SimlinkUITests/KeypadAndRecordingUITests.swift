import XCTest

/// 拨号盘版面稳定、"默认录音"开关的真实点按验证。
///
/// 前提同 `CrossFeatureUITests`：本机 mock 网关在 `SIMLINK_MOCK_URL`（默认 http://127.0.0.1:8800）运行。
@MainActor
final class KeypadAndRecordingUITests: XCTestCase {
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
        app = XCUIApplication()
        app.launchArguments = ["-pairLink", Self.pairLink, "-enableDebugLinks", "YES", "-skipNotificationPrompt", "YES"]
            // 控件按中文标签找：固定界面语言和地区，不受模拟器语言影响。
            + ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        // Duo 外屏、iPad 上 tab 栏在侧边，不一定是 tabBars，按按钮找。
        XCTAssertTrue(app.buttons["电话"].firstMatch.waitForExistence(timeout: 10), "没有进入主界面")
    }

    /// 输入号码时数字键和呼叫键不能移动：第一位数字、号码长到缩小字号、全部删掉，三个时刻都和空号码时一样。
    func testKeypadDoesNotShiftWhileTyping() throws {
        tab("电话").tap()
        app.buttons["拨号盘"].tap()
        let one = app.buttons["1"].firstMatch
        let five = app.buttons["5"].firstMatch
        let call = app.buttons["呼叫"].firstMatch
        XCTAssertTrue(five.waitForExistence(timeout: 3), "拨号盘没有打开")
        let keys = [("1", one), ("5", five), ("呼叫", call)]
        let baseline = try settledFrames(keys)

        one.tap()
        assertFrames(keys, equal: baseline, "输入第一位后")

        // 20 位：远超一行放得下的宽度，号码会缩小字号。
        for digit in "3800138000555123456" {
            app.buttons[String(digit)].firstMatch.tap()
        }
        assertFrames(keys, equal: baseline, "号码长到缩小字号后")

        let delete = app.buttons["删除"].firstMatch
        for _ in 0..<20 { delete.tap() }
        XCTAssertFalse(call.isEnabled, "号码没有删干净")
        assertFrames(keys, equal: baseline, "全部删掉后")
    }

    /// "默认录音"从关到开要先确认：取消则保持关，确认才打开；从开到关不问。
    func testRecordByDefaultAsksBeforeTurningOn() throws {
        tab("设置").tap()
        let toggle = app.switches["默认录音"].firstMatch
        for _ in 0..<6 where !(toggle.exists && toggle.isHittable) {
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(toggle.isHittable, "设置页里没有\"默认录音\"")
        if isOn(toggle) {
            flip(toggle)
            XCTAssertFalse(isOn(toggle), "从开到关不应该要确认")
        }

        let alert = app.alerts["默认录下每一通电话？"]
        flip(toggle)
        XCTAssertTrue(alert.waitForExistence(timeout: 3), "打开前没有确认")
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "法规")).firstMatch.exists, "确认框里没有法规提醒")
        alert.buttons["取消"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 3))
        XCTAssertFalse(isOn(toggle), "取消后开关不该打开")

        flip(toggle)
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        alert.buttons["开启"].tap()
        allowMicrophoneIfAsked()
        XCTAssertTrue(waitUntil(timeout: 3) { self.isOn(toggle) }, "确认后开关没有打开")

        // 还原，免得别的界面测试接通时自动录音。
        flip(toggle)
        XCTAssertTrue(waitUntil(timeout: 3) { !self.isOn(toggle) })
        XCTAssertFalse(alert.exists, "关掉时不应该要确认")
    }

    // MARK: - 工具

    private func tab(_ name: String) -> XCUIElement {
        let bar = app.tabBars.buttons[name]
        return bar.exists ? bar : app.buttons[name].firstMatch
    }

    /// 等 sheet 动画停下：连续两次取到的 frame 一样才算。
    private func settledFrames(_ keys: [(String, XCUIElement)]) throws -> [CGRect] {
        var previous = keys.map { $0.1.frame }
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.25)
            let current = keys.map { $0.1.frame }
            if current == previous { return current }
            previous = current
        }
        XCTFail("拨号盘一直在动")
        return previous
    }

    private func assertFrames(
        _ keys: [(String, XCUIElement)], equal baseline: [CGRect], _ moment: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        for ((name, element), expected) in zip(keys, baseline) {
            let actual = element.frame
            let moved = abs(actual.minX - expected.minX) > 0.5 || abs(actual.minY - expected.minY) > 0.5
                || abs(actual.width - expected.width) > 0.5 || abs(actual.height - expected.height) > 0.5
            XCTAssertFalse(moved, "\(moment)：\"\(name)\" 从 \(expected) 变成了 \(actual)", file: file, line: line)
        }
    }

    private func isOn(_ toggle: XCUIElement) -> Bool {
        (toggle.value as? String) == "1"
    }

    /// 点开关本身（行的右侧），不点标题文字。
    private func flip(_ toggle: XCUIElement) {
        let control = toggle.switches.firstMatch
        if control.exists {
            control.tap()
        } else {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }
    }

    /// 麦克风权限没决定时，开启后会弹系统的权限请求。
    private func allowMicrophoneIfAsked() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.alerts.buttons
            .matching(NSPredicate(format: "label IN %@", ["允许", "Allow", "好", "OK"])).firstMatch
        if allow.waitForExistence(timeout: 2) { allow.tap() }
    }

    private func waitUntil(timeout: TimeInterval, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return condition()
    }
}
