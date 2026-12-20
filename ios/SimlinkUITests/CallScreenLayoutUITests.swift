import XCTest

/// 通话界面中间一块和底部挂断按钮共用一条竖直中线：三个开关按钮、头像、按键音键盘都不能偏。
///
/// 开关按钮的标题比圆宽，一排可能比可用宽度还宽；以前多出来的部分全溢到右边，整排偏右。
/// 前提同 `CrossFeatureUITests`：本机 mock 网关在 `SIMLINK_MOCK_URL`（默认 http://127.0.0.1:8800）运行。
@MainActor
final class CallScreenLayoutUITests: XCTestCase {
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
        // Duo 外屏、iPad 上 tab 栏在侧边，不一定是 tabBars，按按钮找。
        XCTAssertTrue(app.buttons["信息"].firstMatch.waitForExistence(timeout: 10), "没有进入主界面")
        // 等重置后的重新同步落地，免得点到正在刷新的行。
        try await Task.sleep(for: .seconds(2))
    }

    /// 通话中：三个开关按钮整体、头像、挂断按钮的中线一致；展开按键音键盘后 4×3 键盘也和挂断按钮对齐。
    func testInCallContentIsHorizontallyCentered() throws {
        // 通讯录里没有的号码：名字一栏显示号码本身，头像在它正上方。
        let peer = "156 0000 1234"
        openConversation(named: peer)
        barButton("呼叫").tap()

        let hangUp = app.buttons["挂断"]
        XCTAssertTrue(hangUp.waitForExistence(timeout: 5), "没有出现通话界面")
        // mock 4 秒后接通；拨号键盘按钮要接通后才能点。
        let status = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "状态", "通话中")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 10), "通话没有接通")

        let mute = app.buttons["静音"].firstMatch
        let keypad = app.buttons["拨号键盘"].firstMatch
        let speaker = app.buttons["扬声器"].firstMatch
        XCTAssertTrue(keypad.exists)
        // 底下的对话页标题也是这个号码：取状态行正上方那一个。
        let name = try XCTUnwrap(app.staticTexts.matching(identifier: peer).allElementsBoundByIndex
            .filter { $0.frame.maxY <= status.frame.minY + 1 }
            .max { $0.frame.maxY < $1.frame.maxY }, "通话界面上没有号码")

        let axis = hangUp.frame.midX
        let row = (mute.frame.midX + speaker.frame.midX) / 2
        XCTAssertEqual(row, axis, accuracy: 1, "三个开关按钮整体的中线 \(row) 和挂断按钮 \(axis) 不一致")
        XCTAssertEqual(keypad.frame.midX, axis, accuracy: 1, "中间的拨号键盘按钮 \(keypad.frame.midX) 和挂断按钮 \(axis) 不一致")
        let avatar = try avatarMidX(above: name)
        XCTAssertEqual(avatar, axis, accuracy: 1, "头像的中线 \(avatar) 和挂断按钮 \(axis) 不一致")

        keypad.tap()
        let one = app.buttons["1"].firstMatch
        let three = app.buttons["3"].firstMatch
        XCTAssertTrue(three.waitForExistence(timeout: 3), "按键音键盘没有展开")
        XCTAssertTrue(waitUntilStill(one), "按键音键盘一直在动")
        let grid = (one.frame.midX + three.frame.midX) / 2
        let keypadAxis = hangUp.frame.midX
        XCTAssertEqual(grid, keypadAxis, accuracy: 1, "按键音键盘的中线 \(grid) 和挂断按钮 \(keypadAxis) 不一致")
        for digit in ["2", "5", "8", "0"] {
            let key = app.buttons[digit].firstMatch
            XCTAssertEqual(key.frame.midX, keypadAxis, accuracy: 1, "中间一列的 \(digit) 键没有对齐挂断按钮")
        }

        hangUp.tap()
        XCTAssertTrue(hangUp.waitForNonExistence(timeout: 6), "挂断后通话界面没有消失")
    }

    // MARK: - 工具

    /// 头像对辅助功能是隐藏的，取不到 frame：在截图里横扫穿过头像的一行。
    /// 背景是上下渐变，同一行颜色相同，和行首颜色明显不同的像素都属于头像；圆的任意一条水平弦的中点都在圆心的竖线上。
    private func avatarMidX(above name: XCUIElement) throws -> CGFloat {
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        let window = app.frame
        let scale = CGFloat(image.width) / window.width
        // 头像 80pt，下边距 4pt，和名字间距 10pt：名字上方 54pt 是头像正中那一行。
        let y = Int(((name.frame.minY - 54) - window.minY) * scale)
        let line = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: 1)))
        // 画进已知格式的缓冲区再读，不依赖截图本身的像素格式。
        var pixels = [UInt8](repeating: 0, count: image.width * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: 1, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(line, in: CGRect(x: 0, y: 0, width: image.width, height: 1))
            return true
        }
        XCTAssertTrue(drawn)
        func distance(_ x: Int) -> Int {
            (0..<3).reduce(0) { $0 + abs(Int(pixels[x * 4 + $1]) - Int(pixels[$1])) }
        }
        let covered = (0..<image.width).filter { distance($0) > 30 }
        let first = try XCTUnwrap(covered.first, "截图里那一行没有找到头像")
        let last = try XCTUnwrap(covered.last)
        let width = CGFloat(last - first + 1) / scale
        XCTAssertGreaterThan(width, 20, "找到的不像头像（宽 \(width)pt）")
        XCTAssertLessThanOrEqual(width, 81, "找到的不像头像（宽 \(width)pt）")
        return window.minX + CGFloat(first + last + 1) / 2 / scale
    }

    /// 等展开动画停下：连续两次取到的 frame 一样才算。
    private func waitUntilStill(_ element: XCUIElement) -> Bool {
        var previous = element.frame
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.25)
            let current = element.frame
            if current == previous { return true }
            previous = current
        }
        return false
    }

    private func tab(_ name: String) -> XCUIElement {
        let bar = app.tabBars.buttons[name]
        return bar.exists ? bar : app.buttons[name].firstMatch
    }

    /// 导航栏按钮；Duo 外屏上它们挂在侧边，不在 navigationBars 里。
    private func barButton(_ name: String) -> XCUIElement {
        let inBar = app.navigationBars.buttons[name]
        return inBar.exists ? inBar : app.buttons[name].firstMatch
    }

    private func openConversation(named name: String) {
        tab("信息").tap()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", name + "，")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "列表里没有 \(name)")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["composer"].waitForExistence(timeout: 5), "没有进入对话页")
    }

    private static func admin(_ path: String) async throws {
        var request = URLRequest(url: mockURL.appending(path: path))
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        _ = try await URLSession.shared.data(for: request)
    }
}
