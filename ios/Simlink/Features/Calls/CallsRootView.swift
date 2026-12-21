import SimlinkCalls
import SimlinkCore
import SimlinkStore
import SwiftUI
import UIKit
import os

/// 电话 tab：最近通话 + 详情；regular 宽度下没选中记录时右栏就是拨号盘，compact 下拨号盘以 sheet 弹出。
///
/// 选中项、筛选、拨号盘的号码都在 `AppNavigation`，视图里只缓存观察到的通话记录。
struct CallsRootView: View {
    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.scenePhase) private var scenePhase

    /// 观察流的缓存，以服务端同步下来的为准。
    @State private var calls: [CallRecord] = []
    @State private var isLoaded = false

    var body: some View {
        @Bindable var navigation = navigation
        AdaptiveSplitView(selection: $navigation.selectedCallID) {
            RecentCallsList(calls: calls, isLoaded: isLoaded)
        } detail: { id in
            if let record = calls.first(where: { $0.id == id }) {
                CallDetailView(record: record, allCalls: calls)
            } else if isLoaded {
                EmptyStateView(.noCallSelected)
            }
        } placeholder: {
            KeypadView()
                .navigationTitle("拨号")
                .navigationBarTitleDisplayMode(.inline)
        }
        .task(id: ObjectIdentifier(session)) {
            do {
                for try await value in session.database.observeCalls() {
                    calls = value
                    isLoaded = true
                }
            } catch is CancellationError {
            } catch {
                AppLog.app.error("观察通话记录失败：\(String(describing: error), privacy: .public)")
            }
        }
        // 电话 tab 在前台可见时，未接来电就算看过了，角标清零。
        .task(id: MarkSeenTrigger(
            isVisible: navigation.selectedTab == .calls && scenePhase == .active,
            unseen: session.unseenMissedCallCount
        )) {
            guard navigation.selectedTab == .calls, scenePhase == .active, session.unseenMissedCallCount > 0 else { return }
            do {
                try await session.messages.markMissedCallsSeen()
            } catch {
                AppLog.app.error("标记未接来电已看失败：\(ErrorText.describe(error), privacy: .public)")
            }
        }
    }
}

private struct MarkSeenTrigger: Equatable {
    let isVisible: Bool
    let unseen: Int
}

/// 左栏 / compact 首页：最近通话列表。
private struct RecentCallsList: View {
    let calls: [CallRecord]
    let isLoaded: Bool

    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory
    @Environment(\.isSplitLayout) private var isSplitLayout

    private var visibleCalls: [CallRecord] {
        navigation.showsMissedCallsOnly ? calls.filter(\.isMissed) : calls
    }

    var body: some View {
        @Bindable var navigation = navigation
        List(selection: $navigation.selectedCallID) {
            if let warning = CallAvailabilityWarning(session: session) {
                Section {
                    CallAvailabilityBanner(warning: warning)
                }
            }
            if session.microphone.status == .denied {
                Section {
                    MicrophoneDeniedBanner()
                }
            }
            ForEach(visibleCalls) { record in
                row(record)
                    .tag(record.id)
            }
        }
        .listStyle(.plain)
        .overlay {
            if isLoaded, visibleCalls.isEmpty {
                if navigation.showsMissedCallsOnly {
                    ContentUnavailableView("没有未接来电", systemImage: "phone.arrow.down.left")
                } else {
                    EmptyStateView(.noCalls)
                }
            }
        }
        .navigationTitle("电话")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("筛选", selection: $navigation.showsMissedCallsOnly) {
                    Text("全部").tag(false)
                    Text("未接").tag(true)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            ToolbarItem(placement: .primaryAction) {
                Button("拨号盘", systemImage: "circle.grid.3x3.fill") {
                    navigation.showKeypad()
                }
            }
        }
        .refreshable { await session.syncNow() }
        .sheet(isPresented: keypadSheetBinding) {
            KeypadSheet()
        }
        .onChange(of: navigation.isKeypadPresented, initial: true) { _, presented in
            // 宽屏下拨号盘就是"没选中记录时的右栏"。
            if presented, isSplitLayout { navigation.selectedCallID = nil }
        }
        .onChange(of: navigation.selectedCallID) { _, id in
            if id != nil, isSplitLayout { navigation.isKeypadPresented = false }
        }
        .onChange(of: isSplitLayout) { _, split in
            if split {
                // 展开：sheet 收起，拨号盘移到右栏，已输入的号码还在。
                if navigation.isKeypadPresented { navigation.selectedCallID = nil }
            } else if navigation.selectedCallID == nil, !navigation.keypadNumber.isEmpty {
                // 折叠：右栏的拨号盘输到一半，改用 sheet 接着显示。
                navigation.isKeypadPresented = true
            }
        }
    }

    /// 只在 compact 下用 sheet；宽屏时拨号盘在右栏。
    private var keypadSheetBinding: Binding<Bool> {
        Binding(
            // 从别的 tab 跳走（横幅、深链）时 sheet 不能留在别的 tab 上面。
            get: { navigation.isKeypadPresented && !isSplitLayout && navigation.selectedTab == .calls },
            set: { presented in
                if !presented, !isSplitLayout, navigation.selectedTab == .calls { navigation.isKeypadPresented = false }
            }
        )
    }

    @ViewBuilder
    private func row(_ record: CallRecord) -> some View {
        // 能不能打通只是推测，拨出时由 placeCall 提示；只有没有号码的才不给"呼叫"。
        let peer = Peer(record.peer)
        CallRecordRow(record: record, hasRecording: session.recordings.contains(record.id)) { call(record) }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                // 不允许整行滑到底直接拨出：花的是实名卡的话费，必须再点一下。
                if peer.hasDialableNumber {
                    Button("呼叫", systemImage: "phone.fill") { call(record) }
                        .tint(.green)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if peer.hasDialableNumber {
                    Button("发信息", systemImage: "message.fill") { navigation.openThread(record.peer) }
                        .tint(.blue)
                }
                if let number = CallRecordText.copyableNumber(peer) {
                    Button("复制号码", systemImage: "doc.on.doc") { Clipboard.copy(number) }
                        .tint(.gray)
                }
            }
            .contextMenu {
                if peer.hasDialableNumber {
                    Button("呼叫", systemImage: "phone") { call(record) }
                }
                if peer.hasDialableNumber {
                    Button("发信息", systemImage: "message") { navigation.openThread(record.peer) }
                }
                if let number = CallRecordText.copyableNumber(peer) {
                    Button("复制号码", systemImage: "doc.on.doc") { Clipboard.copy(number) }
                }
            }
    }

    private func call(_ record: CallRecord) {
        navigation.placeCall(to: record.peer, in: session)
    }
}

/// compact 下弹出的拨号盘。
private struct KeypadSheet: View {
    @Environment(AppNavigation.self) private var navigation

    var body: some View {
        NavigationStack {
            KeypadView()
                .navigationTitle("拨号")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .close) { navigation.isKeypadPresented = false }
                    }
                }
        }
        .presentationDetents([.large])
    }
}

// MARK: - 打不了电话的提示

/// 电话可能打不出去的原因（按最近一次状态推测，只提示不拦）。正常时为 nil，列表顶部不占地方。文案按界面语言取。
struct CallAvailabilityWarning: Equatable {
    let title: String
    let detail: String
    var isModemOffline = false

    init?(session: Session) {
        if let modem = session.modemStatus {
            if !modem.online {
                title = localized("模块离线")
                detail = localized("电话多半打不出去，也接不到来电。")
                isModemOffline = true
                return
            }
            if !modem.imsRegistered {
                title = localized("VoLTE 未注册")
                detail = localized("模块还没注册上 VoLTE，电话可能打不出去。")
                return
            }
        }
        // 传输层的"注册状态"表示最近一通电话的通话通道能不能连上网关（不是持续探测），下一通连上就恢复。
        if case .failed = session.calls.registrationState {
            title = localized("通话通道未连接")
            detail = localized("上一通电话没能连上网关的通话通道，电话可能打不通。")
            return
        }
        return nil
    }
}

/// 麦克风被拒：照样能打能接（只提示不拦），但对方听不到这边的声音。
private struct MicrophoneDeniedBanner: View {
    var body: some View {
        ListNoticeRow(
            systemImage: "mic.slash.fill", tint: .orange,
            title: localized("没有麦克风权限"),
            detail: localized("通话时对方听不到你的声音。"),
            action: (localized("去设置"), Self.openSettings))
    }

    private static func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

private struct CallAvailabilityBanner: View {
    let warning: CallAvailabilityWarning

    var body: some View {
        if warning.isModemOffline {
            ListNoticeRow.modemOffline(detail: warning.detail)
        } else {
            ListNoticeRow(
                systemImage: "exclamationmark.triangle.fill", tint: .orange,
                title: warning.title, detail: warning.detail)
        }
    }
}
