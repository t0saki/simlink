import XCTest

/// 英文界面的冒烟测试：解除配对 → 英文配对页配对 → 三个 tab → 拨号盘拨一通 → 通话界面 → 挂断 → 设置页。
/// 断言关键的英文标签在，且界面元素（按钮、tab、导航标题、节标题、设置项）里没有中文。
/// 会话列表里的短信正文是 mock 的示例数据（中文），那一屏只查导航栏、工具栏和 tab。
///
/// 前提同 `CrossFeatureUITests`：本机 mock 网关在 `SIMLINK_MOCK_URL`（默认 http://127.0.0.1:8800）运行。
@MainActor
final class EnglishSmokeUITests: XCTestCase {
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
        var request = URLRequest(url: Self.mockURL.appending(path: "/admin/reset"))
        request.httpMethod = "POST"
        _ = try await URLSession.shared.data(for: request)
        app = XCUIApplication()
        app.launchArguments = ["-pairLink", Self.pairLink, "-enableDebugLinks", "YES", "-skipNotificationPrompt", "YES"]
            + ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["Messages"].firstMatch.waitForExistence(timeout: 10), "没有进入英文主界面")
        try await Task.sleep(for: .seconds(2))
    }

    func testEnglishWalkthrough() throws {
        // 解除配对，从英文的配对页重新配对。
        tab("Settings").tap()
        let unpair = app.buttons["Unpair"].firstMatch
        scrollTo(unpair)
        let row = unpair.frame
        unpair.tap()
        XCTAssertTrue(app.staticTexts["Unpair from the Gateway?"].waitForExistence(timeout: 3), "解除配对没有确认")
        // 确认框里的按钮和触发它的那一行同名；按位置点，免得 XCUITest 把它当成列表里的那一行去滚动。
        confirmButton("Unpair", notAt: row).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()

        XCTAssertTrue(app.staticTexts["Connect to Your Home Gateway"].waitForExistence(timeout: 10), "没有回到配对页")
        XCTAssertTrue(app.buttons["Scan Pairing QR Code"].exists)
        XCTAssertTrue(app.staticTexts["Paste Pairing Link"].exists)
        assertNoChinese(app.buttons, app.staticTexts, app.navigationBars, screen: "配对页")

        let field = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.textViews.firstMatch
        field.tap()
        field.typeText(Self.pairLink)
        app.buttons["Continue"].tap()
        XCTAssertTrue(app.navigationBars["Confirm Pairing"].waitForExistence(timeout: 5), "没有进入确认配对页")
        XCTAssertTrue(app.staticTexts["Gateway Address"].exists)
        assertNoChinese(app.buttons, app.staticTexts, app.navigationBars, screen: "确认配对页")
        app.buttons["Pair"].tap()

        // 信息 tab：正文是示例数据，只查导航栏、工具栏、tab。
        XCTAssertTrue(app.navigationBars["Messages"].waitForExistence(timeout: 10), "配对后没有进入信息页")
        XCTAssertTrue(app.buttons["New Message"].exists)
        for name in ["Messages", "Phone", "Settings"] {
            XCTAssertTrue(tab(name).exists, "没有 \(name) tab")
        }
        assertNoChinese(app.navigationBars, app.navigationBars.buttons, app.tabBars.buttons, screen: "信息")

        // 电话 tab：号码和英文摘要，全部检查。
        tab("Phone").tap()
        XCTAssertTrue(app.navigationBars["Phone"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["All"].exists && app.buttons["Missed"].exists, "没有全部 / 未接筛选")
        assertNoChinese(app.buttons, app.staticTexts, app.navigationBars, screen: "最近通话")

        // 拨号盘拨一通。
        app.buttons["Keypad"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Keypad"].waitForExistence(timeout: 3), "拨号盘没有打开")
        for digit in "13912345678" {
            app.buttons[String(digit)].firstMatch.tap()
        }
        XCTAssertTrue(app.staticTexts["139 1234 5678"].waitForExistence(timeout: 3))
        assertNoChinese(app.buttons, app.staticTexts, app.navigationBars, screen: "拨号盘")
        app.buttons["Call"].firstMatch.tap()

        // 通话界面。
        let end = app.buttons["End"]
        XCTAssertTrue(end.waitForExistence(timeout: 5), "没有出现通话界面")
        for name in ["Mute", "Keypad", "Speaker"] {
            XCTAssertTrue(app.buttons[name].exists, "通话界面没有 \(name)")
        }
        let status = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Status")).firstMatch
        XCTAssertTrue(status.exists, "通话界面没有状态行")
        assertNoChinese(app.buttons, app.staticTexts, screen: "通话界面")
        end.tap()
        XCTAssertTrue(end.waitForNonExistence(timeout: 6), "挂断后通话界面没有消失")

        // 设置页，上下两屏都查。
        tab("Settings").tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Modem"].exists || app.staticTexts["MODEM"].exists, "设置页没有模块一节")
        assertNoChinese(app.buttons, app.staticTexts, app.switches, app.navigationBars, screen: "设置（上）")
        // 列表是惰性的，滚走的行会被回收：中段、底部各查一遍。
        let recordAll = app.switches["Record All Calls"].firstMatch
        scrollTo(recordAll)
        assertNoChinese(app.buttons, app.staticTexts, app.switches, screen: "设置（中）")
        let language = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Language")).firstMatch
        scrollTo(language)
        XCTAssertTrue(language.label.contains("English"), "语言一行没有显示当前语言：\(language.label)")
        assertNoChinese(app.buttons, app.staticTexts, app.switches, app.navigationBars, screen: "设置（下）")
    }

    // MARK: - 工具

    /// 汉字、CJK 标点、全角符号。
    private static func containsChinese(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0x3000...0x303F).contains($0.value) || (0x3400...0x4DBF).contains($0.value)
                || (0x4E00...0x9FFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value)
        }
    }

    /// 设置页最下面仅调试构建才有的"调试"一节，按规定不翻译。
    private static let debugOnlyLabels = ["调试", "设备 ID", "网关根地址", "同步游标", "SIP 注册", "前台", "是", "否"]

    private static func isDebugOnly(_ text: String) -> Bool {
        debugOnlyLabels.contains { text == $0 || text.hasPrefix($0 + ",") || text.hasPrefix($0 + " ") }
    }

    private func assertNoChinese(
        _ queries: XCUIElementQuery..., screen: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        for query in queries {
            for element in query.allElementsBoundByIndex where element.exists {
                for text in [element.label, element.identifier, element.value as? String ?? ""]
                where Self.containsChinese(text) && !Self.isDebugOnly(text) {
                    XCTFail("\(screen)里有中文：\(text)", file: file, line: line)
                }
            }
        }
    }

    /// tab 栏在手机上是底部 tabBars，在 Duo 外屏和 iPad 上是侧边栏里的按钮。
    private func tab(_ name: String) -> XCUIElement {
        let bar = app.tabBars.buttons[name]
        return bar.exists ? bar : app.buttons[name].firstMatch
    }

    private func scrollTo(_ element: XCUIElement) {
        for _ in 0..<8 where !(element.exists && element.isHittable) {
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(element.isHittable, "找不到 \(element)")
    }

    /// 确认框里的同名按钮（和触发它的那一行同名，按位置区分；`row` 要在弹出确认框之前取）。
    private func confirmButton(_ name: String, notAt row: CGRect) -> XCUIElement {
        let candidates = app.buttons.matching(NSPredicate(format: "label == %@", name)).allElementsBoundByIndex
        return candidates.first { !$0.frame.intersects(row) } ?? candidates.last!
    }
}
