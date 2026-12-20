import SimlinkCalls
import SimlinkCore
import SwiftUI

/// 一条通话记录的详情：对方是谁、这通电话怎样、录音、和这个号码的近期通话，以及呼叫 / 发信息 / 复制号码。
struct CallDetailView: View {
    let record: CallRecord
    /// 全部通话记录（按时间倒序），用来列出同一号码的近期通话。
    let allCalls: [CallRecord]

    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory

    @State private var copyCount = 0
    /// 这通录音的播放器。换了一条记录、录音被删时重建或清空。
    @State private var player: RecordingPlayer?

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

            if let recordingURL, let player {
                RecordingSection(callID: record.id, url: recordingURL, player: player)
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
        .task(id: recordingURL) {
            player?.stop()
            player = recordingURL.map { RecordingPlayer(url: $0, audio: session.audio) }
        }
        .onChange(of: session.calls.hasLiveCall) { _, isLive in
            if isLive { player?.stop() }
        }
        .onDisappear { player?.stop() }
    }

    private var recordingURL: URL? {
        session.recordings.url(for: record.id)
    }

    private var resultText: String {
        guard let result = record.result else { return localized("进行中") }
        if result == .answered { return localized("已接通") }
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

/// 这通电话的录音：播放 / 暂停、可拖动的进度、分享、删除。
private struct RecordingSection: View {
    let callID: String
    let url: URL
    let player: RecordingPlayer

    @Environment(Session.self) private var session
    /// 拖动进度条时的位置；松手才跳过去，拖动中不被播放进度拉回。
    @State private var scrubTime: TimeInterval?
    @State private var isConfirmingDelete = false

    private var shownTime: TimeInterval { scrubTime ?? player.currentTime }

    var body: some View {
        Section("录音") {
            HStack(spacing: 12) {
                Button {
                    player.toggle()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 36))
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.borderless)
                // 通话占着音频会话，打完再听。
                .disabled(player.isUnavailable || session.calls.hasLiveCall)
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放录音")

                VStack(spacing: 2) {
                    Slider(
                        value: Binding(get: { shownTime }, set: { scrubTime = $0 }),
                        in: 0...max(player.duration, 0.1)
                    ) { editing in
                        if !editing, let scrubTime {
                            player.seek(to: scrubTime)
                            self.scrubTime = nil
                        }
                    }
                    .disabled(player.isUnavailable)
                    .accessibilityLabel("播放进度")
                    .accessibilityValue("\(AppFormat.callDuration(shownTime))，共 \(AppFormat.callDuration(player.duration))")
                    HStack {
                        Text(AppFormat.callClock(shownTime))
                        Spacer()
                        Text(AppFormat.callClock(player.duration))
                    }
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 4)

            ShareLink(item: url) {
                Label("分享录音", systemImage: "square.and.arrow.up")
            }

            Button(role: .destructive) {
                isConfirmingDelete = true
            } label: {
                Label("删除录音", systemImage: "trash")
            }
            // 列表里 destructive 按钮只有文字变红，图标还是强调色。
            .tint(.red)
            .confirmationDialog("删除这通电话的录音？", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
                Button("删除录音", role: .destructive) {
                    player.stop()
                    session.recordings.delete(callID)
                }
            } message: {
                Text("删除后无法恢复。")
            }
        }
    }
}

/// 详情页顶部的快捷操作（图标在上、文字在下），样式参照系统"通讯录"。
private struct ActionTile: View {
    let title: LocalizedStringKey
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
