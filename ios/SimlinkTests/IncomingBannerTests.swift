import Foundation
import SimlinkCore
import Testing
@testable import Simlink

private func incoming(_ id: String, peer: PeerID = "95588", at date: Date, body: String = "来信") -> Message {
    Message(
        id: id, peer: peer, direction: .incoming, body: body,
        timestamp: Int64(date.timeIntervalSince1970 * 1000), status: .received, isRead: false)
}

@MainActor
@Suite("新信息横幅")
struct IncomingBannerTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() {
        // 断言按中文原文写：固定成简体中文，不受跑测试的模拟器语言影响。
        AppLanguage.pin(.simplifiedChinese)
    }

    @Test func freshnessIsMeasuredFromNowAndForegroundStart() {
        let activeSince = now.addingTimeInterval(-600)
        // 刚到的。
        #expect(IncomingBannerCenter.isFresh(now.addingTimeInterval(-5), now: now, activeSince: activeSince))
        // 几小时前的：即使是这次会话开始后才同步进来的也不弹。
        #expect(!IncomingBannerCenter.isFresh(now.addingTimeInterval(-3 * 3600), now: now, activeSince: activeSince))
        // 刚回前台：后台期间（回前台之前）收到的不弹。
        #expect(!IncomingBannerCenter.isFresh(now.addingTimeInterval(-40), now: now, activeSince: now))
        // 时钟差几秒仍然算。
        #expect(IncomingBannerCenter.isFresh(now.addingTimeInterval(-3), now: now, activeSince: now))
    }

    @Test func catchUpSyncAfterBackgroundDoesNotShowBanner() {
        let center = IncomingBannerCenter(isVoiceOverRunning: { true })
        let navigation = AppNavigation()
        center.setActive(true, now: now.addingTimeInterval(-7200))
        center.setActive(false)
        // 中午收到、下午回前台才同步进来的验证码。
        center.setActive(true, now: now)
        center.receive(
            [incoming("old", at: now.addingTimeInterval(-3 * 3600), body: "验证码 482913")],
            navigation: navigation, now: now, displayName: { $0 })
        #expect(center.current == nil)

        center.receive([incoming("new", at: now)], navigation: navigation, now: now, displayName: { $0 })
        #expect(center.current?.id == "new")
        #expect(abs((center.current?.date ?? .distantPast).timeIntervalSince(now)) < 1)
    }

    @Test func noBannerForTheThreadOnScreen() {
        let center = IncomingBannerCenter(isVoiceOverRunning: { true })
        let navigation = AppNavigation()
        center.setActive(true, now: now)
        navigation.openThread("95588")
        center.receive([incoming("m1", at: now)], navigation: navigation, now: now, displayName: { $0 })
        #expect(center.current == nil)
    }

    @Test func announcementSaysWhoAndWhat() {
        let code = VerificationCode.detect(in: "【工商银行】验证码 482913，5分钟内有效。")
        let withCode = IncomingBannerCenter.announcement(name: "工商银行", body: "【工商银行】验证码 482913", code: code)
        #expect(withCode.hasPrefix("工商银行发来验证码"))
        #expect(withCode.contains(CodeChip.spelledOut("482913")))

        let plain = IncomingBannerCenter.announcement(name: "张伟", body: "周末\n打电话", code: nil)
        #expect(plain == "张伟发来新信息：周末 打电话")
    }
}
