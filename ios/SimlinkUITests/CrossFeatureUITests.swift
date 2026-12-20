import XCTest

/// 跨功能衔接的真实点按验证（simctl 只能发深链，点不了按钮）。
///
/// 前提：本机 mock 网关已在运行，地址由环境变量 `SIMLINK_MOCK_URL` 给出（默认 http://127.0.0.1:8800）。
/// app 未配对时用 `-pairLink` 自动配对；已配对到同一个 mock 时直接复用。
@MainActor
final class CrossFeatureUITests: XCTestCase {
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
        try await Self.admin("POST", "/admin/reset")
        app = XCUIApplication()
        // 调试深链和 -pairLink 在模拟器上默认就开；显式带上开关，换到真机跑也一样。
        app.launchArguments = ["-pairLink", Self.pairLink, "-enableDebugLinks", "YES", "-skipNotificationPrompt", "YES"]
            // 控件按中文标签找：固定界面语言和地区，不受模拟器语言影响。
            + ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        // Duo 外屏、iPad 上 tab 栏在侧边，不一定是 tabBars，按按钮找。
        XCTAssertTrue(app.buttons["信息"].firstMatch.waitForExistence(timeout: 10), "没有进入主界面")
        // 等重置后的重新同步（410 → 清库 → 从头拉）落地，免得点到正在刷新的行。
        try await Task.sleep(for: .seconds(2))
    }

    /// 通话详情里点"发信息"，进入同一个号码的对话，输入框可用。
    func testCallDetailSendMessageOpensConversation() throws {
        tab("电话").tap()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "156 0000 1234，")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let message = app.buttons["发信息"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        message.tap()

        XCTAssertTrue(app.navigationBars["156 0000 1234"].waitForExistence(timeout: 5), "没有进入对应的对话")
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
    }

    /// 对话页右上角"呼叫"→ 全屏通话界面 → 挂断后回到对话页。
    func testConversationCallButtonShowsCallScreen() throws {
        // 选一个模拟器通讯录里没有的号码，列表里显示的就是号码本身。
        openConversation(named: "156 0000 1234")
        barButton("呼叫").tap()

        let hangUp = app.buttons["挂断"]
        XCTAssertTrue(hangUp.waitForExistence(timeout: 5), "没有出现通话界面")
        XCTAssertTrue(app.staticTexts["156 0000 1234"].exists)
        hangUp.tap()
        XCTAssertTrue(hangUp.waitForNonExistence(timeout: 6), "挂断后通话界面没有消失")
        XCTAssertTrue(composer.exists, "挂断后没有回到对话页")
    }

    /// 在对话页输入并发送一条短信，发出后输入框清空、气泡出现。
    func testTypeAndSendMessage() throws {
        openConversation(named: "139 1234 5678")
        composer.tap()
        // 库里可能留着上一次的草稿，先清空。
        if let existing = composer.value as? String, !existing.isEmpty, existing != "短信" {
            composer.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
        }
        composer.typeText("界面测试")
        app.buttons["发送"].tap()
        let bubble = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "我：界面测试")).firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 5), "发出的消息没有出现")
        let remaining = composer.value as? String ?? ""
        XCTAssertTrue(remaining.isEmpty || remaining == "短信", "发送后输入框没有清空")
        let sent = NSPredicate(format: "value CONTAINS %@", "已发送")
        expectation(for: sent, evaluatedWith: bubble)
        waitForExpectations(timeout: 8)
    }

    /// 拨号盘逐个按键输入号码并呼叫，号码按手机号分组显示。
    func testKeypadDialing() throws {
        tab("电话").tap()
        app.buttons["拨号盘"].tap()
        for digit in "13912345678" {
            app.buttons[String(digit)].firstMatch.tap()
        }
        XCTAssertTrue(app.staticTexts["139 1234 5678"].waitForExistence(timeout: 3), "号码没有按 3-4-4 分组")
        app.buttons["呼叫"].firstMatch.tap()
        let hangUp = app.buttons["挂断"]
        XCTAssertTrue(hangUp.waitForExistence(timeout: 5))
        hangUp.tap()
        XCTAssertTrue(hangUp.waitForNonExistence(timeout: 6))
    }

    /// 来信横幅：点一下进入对应会话。
    func testBannerTapOpensThread() async throws {
        tab("设置").tap()
        try await Self.admin("POST", "/admin/sms", body: #"{"from":"95588","body":"【工商银行】验证码 271828，界面测试。"}"#)
        XCTAssertTrue(banner.waitForExistence(timeout: 5), "没有弹出横幅")
        // VoiceOver 读的是一个完整的元素：谁发的、内容、验证码。
        XCTAssertTrue(banner.label.hasPrefix("95588，新信息，"), "横幅的无障碍标签不对：\(banner.label)")
        XCTAssertTrue(banner.label.contains("验证码"), "横幅的无障碍标签里没有验证码")
        XCTAssertTrue(app.buttons["复制验证码"].exists, "横幅上没有复制按钮")
        banner.tap()
        XCTAssertTrue(app.navigationBars["95588"].waitForExistence(timeout: 5), "点横幅没有进入会话")
    }

    /// 拨号盘（sheet）开着时来了验证码：横幅盖在 sheet 上面，点它收起拨号盘并进入会话。
    func testBannerShowsAboveKeypadSheet() async throws {
        tab("电话").tap()
        app.buttons["拨号盘"].tap()
        XCTAssertTrue(app.buttons["5"].firstMatch.waitForExistence(timeout: 3), "拨号盘没有打开")
        try await Self.admin("POST", "/admin/sms", body: #"{"from":"95588","body":"【工商银行】验证码 314159，界面测试。"}"#)
        XCTAssertTrue(banner.waitForExistence(timeout: 5), "拨号盘打开时没有弹出横幅")
        XCTAssertTrue(banner.isHittable, "横幅被拨号盘挡住了")
        banner.tap()
        XCTAssertTrue(app.navigationBars["95588"].waitForExistence(timeout: 5), "点横幅没有进入会话")
        XCTAssertFalse(app.buttons["5"].firstMatch.isHittable, "拨号盘没有收起")
    }

    /// 删除单条消息要先确认；取消后消息还在。
    func testDeleteMessageAsksForConfirmation() throws {
        openConversation(named: "139 1234 5678")
        let bubble = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "我：这周回不去，下个月初吧")).firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 5))
        bubble.press(forDuration: 1.0)
        let delete = app.buttons["删除…"]
        XCTAssertTrue(delete.waitForExistence(timeout: 3), "长按菜单里没有删除")
        delete.tap()
        XCTAssertTrue(app.staticTexts["删除这条信息？"].waitForExistence(timeout: 3), "删除前没有确认")
        // 手机上的确认框没有"取消"按钮，点框外收起；iPad 弹出框同理。
        let cancel = app.buttons["取消"].firstMatch
        if cancel.exists { cancel.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap() }
        XCTAssertTrue(app.staticTexts["删除这条信息？"].waitForNonExistence(timeout: 3))
        XCTAssertTrue(bubble.exists, "取消后消息不见了")
    }

    /// 从搜索结果进入对话：滚到命中的那条（不是停在最底部）。
    func testSearchHitScrollsToMessage() async throws {
        let peer = "+8615600001234"
        try await Self.admin("POST", "/admin/sms", body: #"{"from":"\#(peer)","body":"界面测试定位目标：取件码 5-1-2024"}"#)
        for i in 1...30 {
            try await Self.admin("POST", "/admin/sms", body: #"{"from":"\#(peer)","body":"填充消息 \#(i)，把目标顶到屏幕外面。"}"#)
        }
        tab("信息").tap()
        let search = app.searchFields.firstMatch
        // 新来的信息插到列表顶部时，导航栏里的搜索框会收起来，下拉一下才出现。
        if !search.waitForExistence(timeout: 2) { app.collectionViews.firstMatch.swipeDown() }
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("界面测试定位目标")
        let hit = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "界面测试定位目标")).firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout: 5), "搜索没有命中")
        hit.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "没有进入对话页")
        let target = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "156 0000 1234：界面测试定位目标")).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        let scrolled = expectation(for: NSPredicate(format: "isHittable == true"), evaluatedWith: target)
        await fulfillment(of: [scrolled], timeout: 3)
    }

    /// 看起来是固话的号码：新信息页可以选，对话页给输入框，只多一行提示。
    func testLandlineLookingNumberCanStillBeTexted() throws {
        tab("信息").tap()
        barButton("新信息").tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("021 5888 1234")
        let target = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "发信息给 021 5888 1234")).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 3), "固话号码不能选")
        XCTAssertTrue(target.label.contains("可能收不到短信"), "没有提示：\(target.label)")
        target.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "固话号码没有输入框")
        XCTAssertTrue(app.staticTexts["这看起来是固定电话，可能收不到短信"].exists, "输入框上方没有提示")
    }

    // MARK: - 工具

    /// tab 栏在手机上是底部 tabBars，在 Duo 外屏和 iPad 上是侧边栏里的按钮。
    private func tab(_ name: String) -> XCUIElement {
        let bar = app.tabBars.buttons[name]
        return bar.exists ? bar : app.buttons[name].firstMatch
    }

    /// 导航栏按钮；Duo 外屏上它们挂在侧边，不在 navigationBars 里。
    private func barButton(_ name: String) -> XCUIElement {
        let inBar = app.navigationBars.buttons[name]
        return inBar.exists ? inBar : app.buttons[name].firstMatch
    }

    private var composer: XCUIElement {
        app.descendants(matching: .any)["composer"]
    }

    private var banner: XCUIElement {
        app.descendants(matching: .any)["incomingBanner"]
    }

    private func openConversation(named name: String) {
        tab("信息").tap()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", name + "，")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "列表里没有 \(name)")
        row.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "没有进入对话页")
    }

    private static func admin(_ method: String, _ path: String, body: String? = nil) async throws {
        var request = URLRequest(url: mockURL.appending(path: path))
        request.httpMethod = method
        request.httpBody = body.map { Data($0.utf8) }
        let (_, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        XCTAssertTrue((200..<300).contains(status), "\(method) \(path) 返回 \(status)")
    }
}
