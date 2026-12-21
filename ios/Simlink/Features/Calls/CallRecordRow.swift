import SimlinkCore
import SwiftUI

/// 通话记录的文案。纯函数，列表、详情、无障碍共用；按 `AppLanguage` 取，测试可以指定语言。
nonisolated enum CallRecordText {
    /// "来电" / "去电"
    static func direction(_ record: CallRecord, in language: AppLanguage = .current) -> String {
        record.direction == .incoming ? localized("来电", in: language) : localized("去电", in: language)
    }

    /// 结果：接通的显示时长，没接通的显示原因。
    static func outcome(_ record: CallRecord, in language: AppLanguage = .current) -> String {
        guard let result = record.result else { return localized("进行中", in: language) }
        if let duration = record.duration { return AppFormat.callDuration(duration, in: language) }
        switch (record.direction, result) {
        case (_, .answered): return localized("已接通", in: language)
        case (.incoming, .missed), (.incoming, .cancelled): return localized("未接来电", in: language)
        case (.incoming, .rejected): return localized("已拒接", in: language)
        case (.incoming, .busy): return localized("通话中未接", in: language)
        case (.incoming, .failed): return localized("来电失败", in: language)
        case (.outgoing, .cancelled): return localized("已取消", in: language)
        case (.outgoing, .busy): return localized("对方忙", in: language)
        case (.outgoing, .missed), (.outgoing, .rejected): return localized("未接通", in: language)
        case (.outgoing, .failed): return localized("呼叫失败", in: language)
        }
    }

    /// 列表第二行："来电 · 3分12秒"、"未接来电"、"去电 · 已取消"。
    static func summary(_ record: CallRecord, in language: AppLanguage = .current) -> String {
        if record.isMissed { return localized("未接来电", in: language) }
        return "\(direction(record, in: language)) · \(outcome(record, in: language))"
    }

    static func symbol(_ record: CallRecord) -> String {
        record.direction == .incoming ? "phone.arrow.down.left" : "phone.arrow.up.right"
    }

    /// 号码类型的说明，详情页在没有联系人姓名时显示。
    static func kind(_ peer: Peer, in language: AppLanguage = .current) -> String? {
        switch peer.kind {
        case .mobile: localized("手机", in: language)
        case .landline: localized("固定电话", in: language)
        case .international: localized("国际号码", in: language)
        case .shortCode: localized("服务号码", in: language)
        case .smsChannel: localized("短信通道号", in: language)
        case .alphanumeric, .hidden: nil
        }
    }

    /// 复制到剪贴板的号码：模块所在地的拨号形式（补长途冠字 0）、不带空格。隐藏号码返回 nil。
    static func copyableNumber(_ peer: Peer) -> String? {
        guard peer.kind != .hidden else { return nil }
        return peer.displayNumber.filter { $0 != " " }
    }
}

/// 最近通话的一行。点行本身只选中（看详情），行尾的电话按钮才拨出。
///
/// 版式固定：名字和时间同一行（时间在右，名字放不下就截断），第二行是"来电 · 时长"。
/// 辅助功能字号下整体改成竖排。和会话列表的行一致，同一个列表里不会一会儿两行一会儿三行。
struct CallRecordRow: View {
    let record: CallRecord
    var hasRecording = false
    let onCall: () -> Void

    @Environment(PeerDirectory.self) private var directory
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let peer = Peer(record.peer)
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                // 辅助功能大字号下头像会挤掉名字，省掉。
                if !dynamicTypeSize.isAccessibilitySize {
                    PeerAvatar(peer: record.peer)
                }
                texts
            }
            // 行的文字合成一个元素；电话按钮单独可聚焦。
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityText)
            // 能不能打通只是推测，拨出时由 placeCall 提示；只有没有号码的才不给按钮。
            if peer.hasDialableNumber {
                Button(action: onCall) {
                    Image(systemName: "phone.fill")
                        .font(.body)
                        // 选中行是强调色底，按钮要换成白色才看得见。
                        .rowForeground(.tint)
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("呼叫\(directory.displayName(for: record.peer))")
            } else {
                // 不能回拨的行也留出按钮的位置，时间才能对齐。
                Color.clear.frame(width: 32, height: 1)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var texts: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                name.lineLimit(2)
                summary
                time
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    name.lineLimit(1)
                    Spacer(minLength: 4)
                    time.layoutPriority(1)
                }
                summary
            }
        }
    }

    private var name: some View {
        Text(directory.displayName(for: record.peer))
            .font(.headline)
            .rowForeground(record.isMissed ? .alert : .primary)
    }

    private var summary: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: CallRecordText.symbol(record))
                .imageScale(.small)
            Text(CallRecordText.summary(record))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            if hasRecording {
                Image(systemName: "waveform")
                    .imageScale(.small)
                    .accessibilityLabel("有录音")
            }
        }
        .font(.subheadline)
        .rowForeground(.secondary)
    }

    private var time: some View {
        Text(AppFormat.listTimestamp(record.startDate))
            .font(.subheadline)
            .rowForeground(.secondary)
            .lineLimit(1)
    }

    private var accessibilityText: String {
        var parts = [directory.displayName(for: record.peer), CallRecordText.summary(record)]
        if hasRecording { parts.append(localized("有录音")) }
        parts.append(AppFormat.fullTimestamp(record.startDate))
        return spokenList(parts)
    }
}
