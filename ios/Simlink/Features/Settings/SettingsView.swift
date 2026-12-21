import Contacts
import SimlinkCalls
import SimlinkCore
import SimlinkStore
import SwiftUI
import UIKit

/// 设置：模块状态、网关、推送、麦克风、通话录音、通讯录、解除配对、关于（含语言）。
struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(Session.self) private var session
    @Environment(PeerDirectory.self) private var directory

    /// 确认框是否弹出只是瞬时 UI 状态。
    @State private var isConfirmingUnpair = false
    @State private var isUnpairing = false

    var body: some View {
        Form {
            ModemSection()
            GatewaySection()
            PushSection()
            MicrophoneSection()
            RecordingSection()
            ContactsSection()

            Section {
                Button(role: .destructive) {
                    isConfirmingUnpair = true
                } label: {
                    HStack {
                        Text("解除配对")
                        if isUnpairing {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(isUnpairing || app.isUnpairing)
                .confirmationDialog(
                    "解除与网关的配对？",
                    isPresented: $isConfirmingUnpair,
                    titleVisibility: .visible
                ) {
                    Button("解除配对", role: .destructive) {
                        isUnpairing = true
                        Task {
                            await app.unpair()
                            isUnpairing = false
                        }
                    }
                } message: {
                    Text(session.calls.hasLiveCall
                         ? "进行中的通话会被挂断。这台 iPhone 上的短信、通话记录、草稿和录音会被删除。网关上的数据不受影响，重新配对后会再同步回来。"
                         : "这台 iPhone 上的短信、通话记录、草稿和录音会被删除。网关上的数据不受影响，重新配对后会再同步回来。")
                }
            } footer: {
                Text("解除后需要重新扫描配对二维码才能使用。")
            }

            Section("关于") {
                LabeledContent("版本", value: Self.appVersion)
                if let version = session.gatewayStatus?.version, !version.isEmpty {
                    LabeledContent("网关版本", value: version)
                }
                LanguageRow()
            }

            #if DEBUG
            DebugSection()
            #endif
        }
        .navigationTitle("设置")
        .refreshable { await session.refreshGatewayInfo() }
    }

    static var appVersion: String { Session.appVersion }
}

// MARK: - 模块状态

private struct ModemSection: View {
    @Environment(Session.self) private var session

    var body: some View {
        let status = session.gatewayStatus
        let modem = status?.modem
        Section {
            LabeledContent("状态") { StatusBadge.modem(modem) }
            if let modem, modem.online {
                LabeledContent("运营商", value: modem.operatorName ?? localized("未知"))
                LabeledContent("网络", value: modem.rat ?? localized("未知"))
                LabeledContent("信号") {
                    HStack(spacing: 6) {
                        SignalBarsView(bars: modem.signalBars)
                        if let bars = modem.signalBars { Text("\(bars) 格") }
                    }
                }
                LabeledContent("VoLTE") { StatusBadge.volte(modem.imsRegistered) }
                LabeledContent("通话", value: modem.inCall ? localized("通话中") : localized("空闲"))
            }
            if let storage = status?.smsStorage {
                LabeledContent("短信存储", value: "\(storage.used) / \(storage.total)")
            }
            if let number = session.simNumber {
                CopyableRow(title: localized("本机号码"), value: Peer(number).displayNumber, copyText: number)
            }
            Button {
                Task { await session.refreshGatewayInfo() }
            } label: {
                HStack {
                    Text("刷新状态")
                    if session.isRefreshingInfo {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(session.isRefreshingInfo)
        } header: {
            Text("模块")
        } footer: {
            if let error = session.lastRefreshError {
                Text(error).foregroundStyle(.red)
            } else if let status {
                Text("更新于 \(AppFormat.sectionHeader(Date(millisecondsSince1970: status.serverTimestamp)))")
            }
        }
    }
}

/// 点一下复制的行（本机号码等）。标题原样显示，调用方传按界面语言取好的文案。
private struct CopyableRow: View {
    let title: String
    let value: String
    let copyText: String

    @State private var copyCount = 0

    var body: some View {
        Button {
            Clipboard.copy(copyText)
            copyCount += 1
        } label: {
            LabeledContent(title) {
                HStack(spacing: 6) {
                    Text(value).monospacedDigit()
                    Image(systemName: "doc.on.doc")
                        .imageScale(.small)
                        .foregroundStyle(.tint)
                }
            }
        }
        .tint(.primary)
        .sensoryFeedback(.success, trigger: copyCount)
        .accessibilityLabel("\(title) \(value)")
        .accessibilityHint("轻点两下复制")
        .contextMenu {
            Button("复制", systemImage: "doc.on.doc") { Clipboard.copy(copyText) }
        }
    }
}

// MARK: - 网关

private struct GatewaySection: View {
    @Environment(Session.self) private var session

    var body: some View {
        Section {
            // 只显示主机名：密封模式的根地址路径里有 phone-secret。
            LabeledContent("地址", value: session.gatewayHost)
            LabeledContent("端到端加密") {
                session.isEndToEndSealed
                    ? StatusBadge(localized("已开启"), tone: .good)
                    : StatusBadge(localized("未开启"), tone: .warning)
            }
            LabeledContent("实时连接") { StatusBadge.connection(session.connectionState) }
            LabeledContent("同步") { syncLabel }
            Button {
                Task { await session.syncNow() }
            } label: {
                HStack {
                    Text("立即同步")
                    if session.syncState == .syncing {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(session.syncState == .syncing)
        } header: {
            Text("网关")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if case .failed(let error) = session.syncState {
                    Text("上次同步失败：\(ErrorText.describe(error))").foregroundStyle(.red)
                }
                if session.isEndToEndSealed {
                    Text("短信、通话和接口内容在这台 iPhone 和网关之间端到端加密，中转服务器看不到。")
                } else {
                    Text("这次配对没有端到端加密：内容只靠 HTTPS 或局域网保护。")
                }
            }
        }
    }

    @ViewBuilder
    private var syncLabel: some View {
        switch session.syncState {
        case .syncing:
            Text("正在同步…")
        case .idle(let last?):
            Text(AppFormat.sectionHeader(last))
        case .idle(nil):
            Text("尚未同步")
        case .failed:
            StatusBadge(localized("失败"), tone: .bad)
        case .unauthorized:
            StatusBadge(localized("授权已失效"), tone: .bad)
        }
    }
}

// MARK: - 推送

private struct PushSection: View {
    @Environment(PushCenter.self) private var push

    var body: some View {
        Section {
            LabeledContent("通知") { notificationBadge }
            switch push.notificationPermission {
            case .notDetermined:
                Button("允许通知") { push.requestNotificationPermission() }
            case .denied, .provisional, .authorized:
                Button("去系统设置") { Self.openNotificationSettings() }
            case .unknown:
                EmptyView()
            }
            LabeledContent("来电推送") { voipBadge }
        } header: {
            Text("推送")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if case .failed(let reason) = push.voipRegistration {
                    Text("来电推送注册失败：\(reason)。回到前台时会自动重试。").foregroundStyle(.red)
                }
                Text("通知只用于新短信和未接来电的提醒，不允许也不影响后台和锁屏时的来电响铃。")
            }
        }
    }

    @ViewBuilder
    private var notificationBadge: some View {
        switch push.notificationPermission {
        case .authorized: StatusBadge(localized("已允许"), tone: .good)
        case .provisional: StatusBadge(localized("静默送达"), tone: .neutral)
        case .denied: StatusBadge(localized("未允许"), tone: .bad)
        case .notDetermined: StatusBadge(localized("尚未选择"), tone: .neutral)
        case .unknown: Text("…").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var voipBadge: some View {
        switch push.voipRegistration {
        case .registered: StatusBadge(localized("已注册"), tone: .good)
        case .waitingForToken, .reporting: StatusBadge(localized("正在注册…"), tone: .neutral)
        case .failed: StatusBadge(localized("注册失败"), tone: .bad)
        case .inactive: StatusBadge(localized("未注册"), tone: .neutral)
        case .unsupported: StatusBadge(localized("模拟器不支持"), tone: .neutral)
        }
    }

    private static func openNotificationSettings() {
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

// MARK: - 麦克风

/// 打电话要用麦克风。没有权限时照样能打能接（只提示不拦），但对方听不到这边的声音。
private struct MicrophoneSection: View {
    @Environment(Session.self) private var session

    var body: some View {
        let microphone = session.microphone
        Section {
            LabeledContent("麦克风") {
                switch microphone.status {
                case .granted: StatusBadge(localized("已允许"), tone: .good)
                case .denied: StatusBadge(localized("未允许"), tone: .bad)
                case .undetermined: StatusBadge(localized("尚未选择"), tone: .neutral)
                }
            }
            switch microphone.status {
            case .undetermined:
                Button("允许使用麦克风") {
                    Task { _ = await microphone.request() }
                }
            case .denied:
                Button("去系统设置") {
                    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    UIApplication.shared.open(url)
                }
            case .granted:
                EmptyView()
            }
        } header: {
            Text("麦克风")
        } footer: {
            Text("通话和录音都要用麦克风。不允许也能接打电话，但对方听不到你的声音。")
        }
    }
}

// MARK: - 通话录音

private struct RecordingSection: View {
    @Environment(Session.self) private var session
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage(RecordingSettings.recordByDefaultKey) private var recordsByDefault = false
    @State private var isConfirmingEnable = false
    @State private var isConfirmingDeleteAll = false

    private var recordings: RecordingStore { session.recordings }

    var body: some View {
        Section {
            // 从关到开要先确认（录音合不合法得用户自己判断）；确认前开关保持关。从开到关不问。
            Toggle("默认录音", isOn: Binding(
                get: { recordsByDefault },
                set: { on in
                    if on, !recordsByDefault {
                        isConfirmingEnable = true
                    } else {
                        recordsByDefault = on
                    }
                }
            ))
            .alert("默认录下每一通电话？", isPresented: $isConfirmingEnable) {
                Button("开启") { enable() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("开启后，电话接通时会自动开始录音，对方不会收到提示。各个国家和地区对通话录音的规定不同，有的要求事先告知对方或征得对方同意。请确认你的用法符合所在地和对方所在地的法规。")
            }

            if recordsByDefault, session.microphone.status == .denied {
                Text("没有麦克风权限，无法录音")
                    .foregroundStyle(.red)
                Button("去系统设置") {
                    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    UIApplication.shared.open(url)
                }
            }

            LabeledContent("已保存的录音", value: RecordingSummaryText.text(count: recordings.count, bytes: recordings.totalBytes))

            Button("删除全部录音", role: .destructive) {
                isConfirmingDeleteAll = true
            }
            .disabled(recordings.count == 0)
            .confirmationDialog("删除全部录音？", isPresented: $isConfirmingDeleteAll, titleVisibility: .visible) {
                Button("删除全部录音", role: .destructive) { recordings.deleteAll() }
            } message: {
                Text("这台 iPhone 上的 \(recordings.count) 条录音会被删除，删除后无法恢复。")
            }
        } header: {
            Text("通话录音")
        } footer: {
            Text("录音只保存在这台 iPhone 上，不会上传到网关。可以在通话记录的详情里播放、分享和删除。")
        }
        .onAppear {
            session.microphone.refresh()
            recordings.reload()
        }
        .onChange(of: scenePhase) { _, phase in
            // 可能刚从系统设置里改了麦克风权限回来。
            if phase == .active { session.microphone.refresh() }
        }
    }

    private func enable() {
        recordsByDefault = true
        guard session.microphone.status == .undetermined else { return }
        let microphone = session.microphone
        Task { _ = await microphone.request() }
    }
}

/// 设置页"已保存的录音"那一行。
nonisolated enum RecordingSummaryText {
    /// "3 条 · 1.2 MB"（英文 "3 recordings · 1.2 MB"）；没有录音时"无"。不足 0.1 MB 的也显示 0.1，免得有录音却显示 0.0。
    static func text(count: Int, bytes: Int64, in language: AppLanguage = .current) -> String {
        guard count > 0 else { return localized("无", in: language) }
        let megabytes = max(Double(bytes) / 1_000_000, 0.1)
            .formatted(.number.precision(.fractionLength(1)).locale(AppFormat.locale(for: language)))
        return localized("\(count) 条 · \(megabytes) MB", in: language)
    }
}

// MARK: - 通讯录

private struct ContactsSection: View {
    @Environment(PeerDirectory.self) private var directory

    var body: some View {
        Section {
            switch directory.authorization {
            case .authorized, .limited:
                LabeledContent(
                    "通讯录", value: directory.authorization == .limited ? localized("已允许部分联系人") : localized("已允许"))
                LabeledContent("可识别的号码", value: "\(directory.indexedNumberCount)")
            case .notDetermined:
                Button("允许访问通讯录") {
                    Task { await directory.requestAccess() }
                }
            case .denied, .restricted:
                LabeledContent(
                    "通讯录", value: directory.authorization == .restricted ? localized("受限制") : localized("未允许"))
                Button("去系统设置开启") { directory.openSystemSettings() }
            @unknown default:
                LabeledContent("通讯录", value: localized("未知"))
            }
        } header: {
            Text("通讯录")
        } footer: {
            Text("允许后，号码会显示成通讯录里的姓名。通讯录只在这台设备上读取，不会上传。")
        }
    }
}

// MARK: - 语言

/// 当前的界面语言。点一下打开系统设置里本 app 的页面，那里可以单独给 Simlink 选语言。
private struct LanguageRow: View {
    var body: some View {
        Button {
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        } label: {
            LabeledContent("语言") {
                HStack(spacing: 6) {
                    Text(Self.name(of: .current))
                    Image(systemName: "arrow.up.forward.app")
                        .imageScale(.small)
                        .foregroundStyle(.tint)
                }
            }
        }
        .tint(.primary)
        .accessibilityHint("在系统设置里更改")
    }

    /// 语言名用它自己的写法（"简体中文"、"English"），和系统设置里的一致，不进 String Catalog。
    static func name(of language: AppLanguage) -> String {
        language.locale.localizedString(forIdentifier: language.rawValue) ?? language.rawValue
    }
}

// MARK: - 调试

#if DEBUG
/// 只在调试构建里有，不翻译：行标题、取值都原样显示（`verbatim`），不进 String Catalog。
private struct DebugSection: View {
    @Environment(Session.self) private var session
    @State private var cursor = "…"

    var body: some View {
        Section {
            row("设备 ID", session.credentials.deviceID)
            // 路径不显示：密封模式下里面是 phone-secret。
            row("网关根地址", Self.redacted(session.credentials.baseURL))
            row("同步游标", cursor)
            row("通话路径", session.callTransport.activePath.map { String(describing: $0) } ?? "未判定")
            row("通话通道", String(describing: session.calls.registrationState))
            row("前台", session.isForeground ? "是" : "否")
        } header: {
            Text(verbatim: "调试")
        }
        .font(.footnote)
        .textSelection(.enabled)
        .task(id: session.syncState) {
            cursor = (try? await session.database.cursor()) ?? "?"
        }
    }

    /// `scheme://host:port`，有路径时只标一个"/…"。
    private static func redacted(_ url: URL) -> String {
        let origin = "\(url.scheme ?? "?")://\(url.displayHost)"
        let path = url.path()
        return path.isEmpty || path == "/" ? origin : origin + "/…"
    }

    /// 传 `String` 变量给 `LabeledContent` 走的是不查表的重载。
    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent(title, value: value)
    }
}
#endif
