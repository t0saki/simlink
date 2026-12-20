import Foundation
import SimlinkCalls
import SimlinkCore
import SimlinkStore
import Testing
@testable import Simlink

/// app 层文案的中英文抽样。中文断言按原文写（全局固定成简体中文）；英文一律用带 `in: .english` 的接口，
/// 不把全局语言改成英文（别的 suite 并行跑，断言的是中文）。
@MainActor
@Suite("app 文案的语言")
struct AppLocalizationTests {
    let calendar = Calendar.current
    /// 2026-12-17（星期四）中午，本地时区。
    let now: Date

    init() {
        AppLanguage.pin(.simplifiedChinese)
        now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
    }

    private func date(month: Int = 12, day: Int, hour: Int, minute: Int = 0, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    /// 时刻的写法交给系统（随地区的 12/24 小时制），这里按同一个 locale 算出来再拼。
    private func time(_ date: Date, _ language: AppLanguage) -> String {
        date.formatted(.dateTime.hour().minute().locale(AppFormat.locale(for: language)))
    }

    // MARK: - 时间

    @Test("列表时间：今天只显示时刻，昨天，一周内显示星期，今年月日，更早带年份")
    func listTimestamp() {
        let today = date(day: 17, hour: 0, minute: 27)
        #expect(AppFormat.listTimestamp(today, now: now) == time(today, .simplifiedChinese))
        #expect(AppFormat.listTimestamp(today, now: now, in: .english) == time(today, .english))

        let yesterday = date(day: 16, hour: 23, minute: 59)
        #expect(AppFormat.listTimestamp(yesterday, now: now) == "昨天")
        #expect(AppFormat.listTimestamp(yesterday, now: now, in: .english) == "Yesterday")

        let monday = date(day: 14, hour: 9)
        #expect(AppFormat.listTimestamp(monday, now: now) == "星期一")
        #expect(AppFormat.listTimestamp(monday, now: now, in: .english) == "Monday")

        let march = date(month: 3, day: 5, hour: 9)
        let english = AppFormat.listTimestamp(march, now: now, in: .english)
        #expect(english.contains("3") && english.contains("5") && !english.contains("2026"))
        #expect(!AppFormat.listTimestamp(march, now: now).contains("2026"))

        let lastYear = date(month: 11, day: 30, hour: 9, year: 2025)
        #expect(AppFormat.listTimestamp(lastYear, now: now, in: .english).contains("2025"))
        #expect(AppFormat.listTimestamp(lastYear, now: now).contains("2025"))
    }

    @Test("对话里的时间标题：今天 / 昨天带时刻，星期、月日、年份后面接时刻")
    func sectionHeader() {
        let today = date(day: 17, hour: 0, minute: 27)
        #expect(AppFormat.sectionHeader(today, now: now) == "今天 \(time(today, .simplifiedChinese))")
        #expect(AppFormat.sectionHeader(today, now: now, in: .english) == "Today \(time(today, .english))")

        let yesterday = date(day: 16, hour: 9, minute: 12)
        #expect(AppFormat.sectionHeader(yesterday, now: now) == "昨天 \(time(yesterday, .simplifiedChinese))")
        #expect(AppFormat.sectionHeader(yesterday, now: now, in: .english) == "Yesterday \(time(yesterday, .english))")

        let tuesday = date(day: 15, hour: 10)
        #expect(AppFormat.sectionHeader(tuesday, now: now) == "星期二 \(time(tuesday, .simplifiedChinese))")
        #expect(AppFormat.sectionHeader(tuesday, now: now, in: .english) == "Tuesday \(time(tuesday, .english))")

        let lastYear = date(month: 11, day: 30, hour: 9, year: 2025)
        let english = AppFormat.sectionHeader(lastYear, now: now, in: .english)
        #expect(english.contains("2025") && english.hasSuffix(time(lastYear, .english)))
    }

    @Test("完整时间带星期，跟着语言走")
    func fullTimestamp() {
        let monday = date(day: 14, hour: 9)
        #expect(AppFormat.fullTimestamp(monday).contains("星期一"))
        #expect(AppFormat.fullTimestamp(monday, in: .english).contains("Monday"))
    }

    @Test("通话时长", arguments: [
        (0.0, "0秒", "0 sec"),
        (45, "45秒", "45 sec"),
        (59.6, "1分钟", "1 min"),
        (96, "1分36秒", "1 min 36 sec"),
        (180, "3分钟", "3 min"),
        (192, "3分12秒", "3 min 12 sec"),
        (3600, "1小时", "1 hr"),
        (3720, "1小时2分", "1 hr 2 min"),
        (7322, "2小时2分", "2 hr 2 min"),
    ])
    func callDuration(seconds: Double, chinese: String, english: String) {
        #expect(AppFormat.callDuration(seconds) == chinese)
        #expect(AppFormat.callDuration(seconds, in: .english) == english)
    }

    // MARK: - 数量

    @Test("带数量的文案分单复数")
    func plurals() {
        #expect(localized("\(1) 格", in: .english) == "1 bar")
        #expect(localized("\(4) 格", in: .english) == "4 bars")
        #expect(localized("\(4) 格") == "4 格")
        #expect(localized("将拆成 \(2) 条短信", in: .english) == "Will be sent as 2 text messages")
        #expect(localized("超出 \(1) 个字，一次最多 \(1000) 个字", in: .english) == "1 character over the 1,000-character limit")
        #expect(localized("超出 \(12) 个字，一次最多 \(1000) 个字", in: .english) == "12 characters over the 1,000-character limit")
        #expect(localized("超出 \(12) 个字，一次最多 \(70) 个字") == "超出 12 个字，一次最多 70 个字")
        #expect(localized("这台 iPhone 上的 \(1) 条录音会被删除，删除后无法恢复。", in: .english)
            == "1 recording on this iPhone will be deleted. This can't be undone.")
        #expect(localized("这台 iPhone 上的 \(3) 条录音会被删除，删除后无法恢复。", in: .english)
            == "3 recordings on this iPhone will be deleted. This can't be undone.")
    }

    // MARK: - 通话

    private func record(
        _ direction: CallRecord.Direction, _ result: CallRecord.Result?, seconds: Int64? = nil
    ) -> CallRecord {
        CallRecord(
            id: "c", peer: "+8613800138000", direction: direction, startTimestamp: 1_000,
            answerTimestamp: seconds.map { _ in 2_000 }, endTimestamp: seconds.map { 2_000 + $0 * 1000 }, result: result)
    }

    @Test("通话记录的摘要和号码类型")
    func callRecordText() {
        let answered = record(.incoming, .answered, seconds: 192)
        #expect(CallRecordText.summary(answered) == "来电 · 3分12秒")
        #expect(CallRecordText.summary(answered, in: .english) == "Incoming · 3 min 12 sec")
        #expect(CallRecordText.summary(record(.incoming, .missed), in: .english) == "Missed Call")
        #expect(CallRecordText.summary(record(.outgoing, .cancelled)) == "去电 · 已取消")
        #expect(CallRecordText.summary(record(.outgoing, .cancelled), in: .english) == "Outgoing · Canceled")
        #expect(CallRecordText.summary(record(.outgoing, .busy), in: .english) == "Outgoing · Busy")
        #expect(CallRecordText.outcome(record(.outgoing, nil), in: .english) == "In Progress")
        #expect(CallRecordText.kind(Peer("+8613800138000"), in: .english) == "Mobile")
        #expect(CallRecordText.kind(Peer("95588")) == "服务号码")
    }

    private func call(_ phase: CallPhase, connected: TimeInterval? = nil) -> CallSession {
        let start = Date(timeIntervalSince1970: 1_000)
        return CallSession(
            id: "c", peer: "+8613800138000", direction: .outgoing, phase: phase, startedAt: start,
            connectedAt: connected.map { _ in start }, endedAt: connected.map { start.addingTimeInterval($0) })
    }

    @Test("通话界面的状态行：阶段的叫法来自包里，振铃带省略号")
    func callStatus() {
        #expect(CallStatusText.text(for: call(.dialing)) == "正在呼叫…")
        #expect(CallStatusText.text(for: call(.dialing), in: .english) == "Calling…")
        #expect(CallStatusText.text(for: call(.remoteRinging)) == "对方振铃中…")
        #expect(CallStatusText.text(for: call(.remoteRinging), in: .english) == "Ringing…")
        #expect(CallStatusText.text(for: call(.incomingRinging), in: .english) == "Incoming")
        #expect(CallStatusText.text(for: call(.connecting), in: .english) == "Connecting…")
        #expect(CallStatusText.text(for: call(.ended(.localHangUp), connected: 42), in: .english) == "Call Ended · 0:42")
        #expect(CallStatusText.text(for: call(.ended(.noAnswer))) == "无人接听")
        #expect(CallStatusText.text(for: call(.ended(.failed("Modem offline"))), in: .english) == "Call Failed: Modem offline")
        #expect(CallStatusText.spokenStatus(call(.active, connected: 96), in: .english) == "In call, 1 min 36 sec")
        #expect(CallStatusText.spokenStatus(call(.active, connected: 96)) == "通话中，1分36秒")
    }

    @Test("去电前的提示")
    func callStartIssue() {
        let issue = CallStartIssue(error: .emergencyNumber(.domestic), number: "110", overrides: [], fromKeypad: false)
        #expect(issue.title == "紧急号码")
        #expect(issue.title(in: .english) == "Emergency Number")
        let offline = CallStartIssue(error: .modemOffline, number: "13800138000", overrides: [], fromKeypad: true)
        #expect(offline.title(in: .english) == "Modem Offline")
        #expect(offline.message(in: .english).hasPrefix("The modem at home was offline"))
    }

    // MARK: - 状态、错误

    @Test("状态标签")
    func statusBadges() {
        #expect(StatusBadge.modem(nil).text == "未知")
        #expect(StatusBadge.modem(ModemStatus(online: false), in: .english).text == "Offline")
        #expect(StatusBadge.connection(.connected, in: .english).text == "Connected")
        #expect(StatusBadge.volte(false, in: .english).text == "Not Registered")
    }

    @Test("服务端错误：认识的错误码用 app 的说法，不认识的回退服务端原文，没有原文时显示状态码")
    func serverErrors() {
        let known = GatewayError.server(status: 400, code: "too_long", message: "短信过长")
        #expect(ErrorText.describe(known) == "短信太长")
        #expect(ErrorText.describe(known, in: .english) == "The text message is too long")
        let unknown = GatewayError.server(status: 400, code: "bad_number", message: "号码格式不对")
        #expect(ErrorText.describe(unknown, in: .english) == "号码格式不对", "不认识的码只能显示服务端原文")
        let empty = GatewayError.server(status: 502, code: "", message: "")
        #expect(ErrorText.describe(empty) == "网关出错（502）")
        #expect(ErrorText.describe(empty, in: .english) == "Gateway error (502)")
        #expect(ErrorText.describe(GatewayError.transport("x"), in: .english) == "Can't reach the gateway; check your network")
        #expect(ErrorText.describe(CancellationError(), in: .english) == "Canceled")
        #expect(ErrorText.pairing(GatewayError.server(status: 400, code: "bad_code", message: ""), in: .english)
            == "The pairing code is invalid or has expired. Generate a new QR code on the gateway.")
        #expect(ErrorText.pairingLink(.wrongScheme("https"), in: .english) == "This isn't a Simlink pairing link")
        #expect(MessagesErrorText.compose(MessageService.ComposeError.tooLong(length: 1200, limit: 1000), in: .english)
            == "The message has 1,200 characters, over the gateway's limit of 1,000.")
    }

    // MARK: - 无障碍

    @Test("横幅播报：两种码各一整句，几段话用各自语言的分隔符")
    func announcements() {
        let code = VerificationCode.detect(in: "【工商银行】验证码 482913，5分钟内有效。")
        #expect(IncomingBannerCenter.announcement(name: "ICBC", body: "", code: code, in: .english)
            == "ICBC sent a verification code: 4 8 2 9 1 3")
        let pickup = VerificationCode.detect(in: "【丰巢】取件码 3-2-1047，请尽快取件。")
        #expect(IncomingBannerCenter.announcement(name: "Hive Box", body: "", code: pickup, in: .english)
            .hasPrefix("Hive Box sent a pickup code: "))
        #expect(IncomingBannerCenter.announcement(name: "Wei", body: "See you\nat 7", code: nil, in: .english)
            == "New message from Wei: See you at 7")
        #expect(spokenList(["A", "B"], in: .english) == "A, B")
        #expect(spokenList(["甲", "乙"]) == "甲，乙")
    }

    @Test("同一句中文的两种译法：通话界面的\"录音\"按钮是动作，通话详情的节标题是名词")
    func recordDisambiguation() {
        let button = LocalizedStringResource("CALL_RECORD_BUTTON", defaultValue: "录音")
        var english = button
        english.locale = AppLanguage.english.locale
        var chinese = button
        chinese.locale = AppLanguage.simplifiedChinese.locale
        #expect(String(localized: english) == "Record")
        #expect(String(localized: chinese) == "录音")
        #expect(localized("录音", in: .english) == "Recording")
    }
}
