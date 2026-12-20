import Contacts
import SimlinkCalls
import SimlinkStore
import SwiftUI

/// 设置：模块状态、网关、通讯录、解除配对、关于。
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
                         ? "进行中的通话会被挂断。这台 iPhone 上的短信、通话记录和草稿会被删除。网关上的数据不受影响，重新配对后会再同步回来。"
                         : "这台 iPhone 上的短信、通话记录和草稿会被删除。网关上的数据不受影响，重新配对后会再同步回来。")
                }
            } footer: {
                Text("解除后需要重新扫描配对二维码才能使用。")
            }

            Section("关于") {
                LabeledContent("版本", value: Self.appVersion)
                if let version = session.gatewayStatus?.version, !version.isEmpty {
                    LabeledContent("网关版本", value: version)
                }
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
                LabeledContent("运营商", value: modem.operatorName ?? "未知")
                LabeledContent("网络", value: modem.rat ?? "未知")
                LabeledContent("信号") {
                    HStack(spacing: 6) {
                        SignalBarsView(bars: modem.signalBars)
                        if let bars = modem.signalBars { Text("\(bars) 格") }
                    }
                }
                LabeledContent("VoLTE") { StatusBadge.volte(modem.imsRegistered) }
                LabeledContent("通话", value: modem.inCall ? "通话中" : "空闲")
            }
            if let storage = status?.smsStorage {
                LabeledContent("短信存储", value: "\(storage.used) / \(storage.total)")
            }
            if let number = session.simNumber {
                CopyableRow(title: "本机号码", value: Peer(number).displayNumber, copyText: number)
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

/// 点一下复制的行（本机号码等）。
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
            LabeledContent("地址", value: session.gatewayHost)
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
            if case .failed(let error) = session.syncState {
                Text("上次同步失败：\(ErrorText.describe(error))").foregroundStyle(.red)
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
            StatusBadge("失败", tone: .bad)
        case .unauthorized:
            StatusBadge("授权已失效", tone: .bad)
        }
    }
}

// MARK: - 通讯录

private struct ContactsSection: View {
    @Environment(PeerDirectory.self) private var directory

    var body: some View {
        Section {
            switch directory.authorization {
            case .authorized, .limited:
                LabeledContent("通讯录", value: directory.authorization == .limited ? "已允许部分联系人" : "已允许")
                LabeledContent("可识别的号码", value: "\(directory.indexedNumberCount)")
            case .notDetermined:
                Button("允许访问通讯录") {
                    Task { await directory.requestAccess() }
                }
            case .denied, .restricted:
                LabeledContent("通讯录", value: directory.authorization == .restricted ? "受限制" : "未允许")
                Button("去系统设置开启") { directory.openSystemSettings() }
            @unknown default:
                LabeledContent("通讯录", value: "未知")
            }
        } header: {
            Text("通讯录")
        } footer: {
            Text("允许后，号码会显示成通讯录里的姓名。通讯录只在这台设备上读取，不会上传。")
        }
    }
}

// MARK: - 调试

#if DEBUG
private struct DebugSection: View {
    @Environment(Session.self) private var session
    @State private var cursor = "…"

    var body: some View {
        Section("调试") {
            LabeledContent("设备 ID", value: session.credentials.deviceID)
            LabeledContent("网关根地址", value: session.credentials.baseURL.absoluteString)
            LabeledContent("同步游标", value: cursor)
            LabeledContent("SIP 注册", value: String(describing: session.calls.registrationState))
            LabeledContent("前台", value: session.isForeground ? "是" : "否")
            if let sip = session.gatewayConfig?.sip {
                LabeledContent("SIP", value: "\(sip.username)@\(sip.host):\(sip.port) \(sip.transport)")
            }
        }
        .font(.footnote)
        .textSelection(.enabled)
        .task(id: session.syncState) {
            cursor = (try? await session.database.cursor()) ?? "?"
        }
    }
}
#endif
