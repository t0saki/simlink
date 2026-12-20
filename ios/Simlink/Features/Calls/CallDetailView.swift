import SimlinkCore
import SwiftUI

/// 一条通话记录的详情：对方是谁、这通电话怎样、和这个号码的近期通话，以及呼叫 / 发信息 / 复制号码。
struct CallDetailView: View {
    let record: CallRecord
    /// 全部通话记录（按时间倒序），用来列出同一号码的近期通话。
    let allCalls: [CallRecord]

    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory

    @State private var copyCount = 0

    private var peer: Peer { Peer(record.peer) }

    private var recentCalls: [CallRecord] {
        Array(allCalls.lazy.filter { $0.peer == record.peer && $0.id != record.id }.prefix(20))
    }

    var body: some View {
        List {
            Section {
                header
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
            }

            if peer.kind != .hidden {
                Section {
                    actions
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                }
            }

            Section {
                LabeledContent("时间", value: AppFormat.fullTimestamp(record.startDate))
                LabeledContent("类型", value: CallRecordText.direction(record))
                LabeledContent("结果") {
                    Text(resultText)
                        .foregroundStyle(record.isMissed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                }
                if let duration = record.duration {
                    LabeledContent("时长", value: AppFormat.callDuration(duration))
                }
            } header: {
                Text("这通电话")
            }

            if !recentCalls.isEmpty {
                Section("近期通话") {
                    ForEach(recentCalls) { other in
                        RecentCallLine(record: other)
                    }
                }
            }
        }
        // 名字已经在页面顶部大字显示，导航栏不再重复。
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.success, trigger: copyCount)
    }

    private var resultText: String {
        guard let result = record.result else { return "进行中" }
        if result == .answered { return "已接通" }
        return CallRecordText.outcome(record)
    }

    private var header: some View {
        VStack(spacing: 8) {
            PeerAvatar(peer: record.peer, size: 88)
            Text(directory.displayName(for: record.peer))
                .font(.title2.bold())
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    /// 有联系人姓名时显示号码，否则显示号码类型（"手机"、"服务号码"）。
    private var subtitle: String? {
        if directory.contactName(for: record.peer) != nil { return peer.displayNumber }
        return CallRecordText.kind(peer)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            // 能不能打通、收不收得到短信只是推测，由各自入口提示；只有没有号码的才置灰。
            ActionTile(title: "呼叫", systemImage: "phone.fill", isEnabled: peer.hasDialableNumber) {
                navigation.placeCall(to: record.peer, in: session)
            }
            ActionTile(title: "发信息", systemImage: "message.fill", isEnabled: peer.hasDialableNumber) {
                navigation.openThread(record.peer)
            }
            ActionTile(title: "复制号码", systemImage: "doc.on.doc", isEnabled: true) {
                if let number = CallRecordText.copyableNumber(peer) {
                    Clipboard.copy(number)
                    copyCount += 1
                }
            }
        }
    }
}

/// 详情页顶部的快捷操作（图标在上、文字在下），样式参照系统"通讯录"。
private struct ActionTile: View {
    let title: String
    let systemImage: String
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .frame(height: 26)
                Text(title)
                    .font(.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.roundedRectangle(radius: 12))
        .disabled(!isEnabled)
    }
}

/// 详情页"近期通话"里的一行：时间在左，方向和结果在右。
private struct RecentCallLine: View {
    let record: CallRecord

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: CallRecordText.symbol(record))
                .foregroundStyle(record.isMissed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(AppFormat.sectionHeader(record.startDate))
            Spacer(minLength: 8)
            Text(CallRecordText.summary(record))
                .foregroundStyle(record.isMissed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}
