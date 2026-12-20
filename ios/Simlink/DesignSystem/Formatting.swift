import Foundation
import SimlinkCalls
import SwiftUI

/// 界面统一的时间、时长格式。全部中文，跟随系统的 12/24 小时制。
nonisolated enum AppFormat {
    /// 简体中文 + 用户的地区和时制偏好。界面只有中文，不能直接用 `Locale.current`（设备可能是英文）。
    static var locale: Locale {
        var components = Locale.Components(locale: .autoupdatingCurrent)
        components.languageComponents = .init(languageCode: .chinese, script: .hanSimplified, region: components.region)
        return Locale(components: components)
    }

    // MARK: - 会话列表、通话记录

    /// 列表里的相对时间：今天显示时刻，昨天，一周内显示星期，今年显示月日，更早带年份。
    static func listTimestamp(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let locale = locale
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(.dateTime.hour().minute().locale(locale))
        }
        if calendar.isDateInYesterday(date, relativeTo: now) {
            return "昨天"
        }
        if let days = calendar.daysBetween(date, and: now), days < 7, days > 0 {
            return date.formatted(.dateTime.weekday(.wide).locale(locale))
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.defaultDigits).day().locale(locale))
        }
        return date.formatted(.dateTime.year().month(.defaultDigits).day().locale(locale))
    }

    // MARK: - 对话页

    /// 对话里分组的时间标题："今天 14:05"、"昨天 09:12"、"星期三 10:00"、"12月3日 10:00"、"2025年12月3日 10:00"。
    static func sectionHeader(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let locale = locale
        let time = date.formatted(.dateTime.hour().minute().locale(locale))
        if calendar.isDate(date, inSameDayAs: now) { return "今天 \(time)" }
        if calendar.isDateInYesterday(date, relativeTo: now) { return "昨天 \(time)" }
        if let days = calendar.daysBetween(date, and: now), days < 7, days > 0 {
            return date.formatted(.dateTime.weekday(.wide).locale(locale)) + " " + time
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.defaultDigits).day().locale(locale)) + " " + time
        }
        return date.formatted(.dateTime.year().month(.defaultDigits).day().locale(locale)) + " " + time
    }

    /// 两条消息间隔超过这个值就插一个时间标题。
    static let sectionGap: TimeInterval = 15 * 60

    /// 完整的日期时间，用于详情页、无障碍朗读。
    static func fullTimestamp(_ date: Date) -> String {
        date.formatted(.dateTime.year().month(.defaultDigits).day().weekday(.wide).hour().minute().locale(locale))
    }

    // MARK: - 通话

    /// 通话记录里的时长："45秒"、"3分12秒"、"1小时2分"。
    static func callDuration(_ interval: TimeInterval) -> String {
        let total = interval.isFinite ? max(0, Int(interval.rounded())) : 0
        let hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        if hours > 0 { return minutes > 0 ? "\(hours)小时\(minutes)分" : "\(hours)小时" }
        if minutes > 0 { return seconds > 0 ? "\(minutes)分\(seconds)秒" : "\(minutes)分钟" }
        return "\(seconds)秒"
    }

    /// 通话中的计时："0:42"、"12:05"、"1:02:03"。规则在 SimlinkCalls 里（有单测），这里不再写一份。
    static func callClock(_ interval: TimeInterval) -> String {
        CallDurationFormat.string(from: interval)
    }
}

extension Calendar {
    /// 两个日期之间相隔的自然日数（按各自当天零点算）。
    nonisolated func daysBetween(_ from: Date, and to: Date) -> Int? {
        dateComponents([.day], from: startOfDay(for: from), to: startOfDay(for: to)).day
    }

    nonisolated func isDateInYesterday(_ date: Date, relativeTo now: Date) -> Bool {
        daysBetween(date, and: now) == 1
    }
}

#Preview("时间格式") {
    let now = Date.now
    let samples: [(String, Date)] = [
        ("刚才", now.addingTimeInterval(-120)),
        ("昨天", now.addingTimeInterval(-86_400)),
        ("三天前", now.addingTimeInterval(-3 * 86_400)),
        ("一个月前", now.addingTimeInterval(-30 * 86_400)),
        ("去年", now.addingTimeInterval(-400 * 86_400)),
    ]
    List {
        Section("列表时间") {
            ForEach(samples, id: \.0) { LabeledContent($0.0, value: AppFormat.listTimestamp($0.1)) }
        }
        Section("对话时间标题") {
            ForEach(samples, id: \.0) { LabeledContent($0.0, value: AppFormat.sectionHeader($0.1)) }
        }
        Section("通话时长") {
            ForEach([7.0, 65, 192, 3720], id: \.self) {
                LabeledContent(AppFormat.callClock($0), value: AppFormat.callDuration($0))
            }
        }
    }
}
