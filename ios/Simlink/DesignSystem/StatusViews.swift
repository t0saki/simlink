import SimlinkCore
import SwiftUI

/// 信号格数。用系统的 `cellularbars` 符号，按 0…5 格填充；nil 显示为空格并标"未知"。
struct SignalBarsView: View {
    let bars: Int?
    var maxBars = 5

    var body: some View {
        Image(systemName: "cellularbars", variableValue: fraction)
            .symbolRenderingMode(.hierarchical)
            .accessibilityLabel("信号")
            .accessibilityValue(bars.map { localized("\($0) 格") } ?? localized("未知"))
    }

    private var fraction: Double {
        guard let bars, maxBars > 0 else { return 0 }
        return Double(min(max(bars, 0), maxBars)) / Double(maxBars)
    }
}

/// 小圆点 + 文字的状态标签，用在设置页和列表顶部。文字原样显示，调用方传已经按界面语言取好的文案。
struct StatusBadge: View {
    enum Tone {
        case good, warning, bad, neutral

        var color: Color {
            switch self {
            case .good: .green
            case .warning: .orange
            case .bad: .red
            case .neutral: .secondary
            }
        }
    }

    let text: String
    let tone: Tone

    init(_ text: String, tone: Tone) {
        self.text = text
        self.tone = tone
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tone.color)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(text)
        }
    }
}

extension StatusBadge {
    /// 模块在线状态。
    static func modem(_ status: ModemStatus?, in language: AppLanguage = .current) -> StatusBadge {
        guard let status else { return StatusBadge(localized("未知", in: language), tone: .neutral) }
        if !status.online { return StatusBadge(localized("离线", in: language), tone: .bad) }
        if status.inCall { return StatusBadge(localized("通话中", in: language), tone: .warning) }
        return StatusBadge(localized("在线", in: language), tone: .good)
    }

    /// 事件流连接状态。
    static func connection(_ state: GatewayEventStream.ConnectionState, in language: AppLanguage = .current) -> StatusBadge {
        switch state {
        case .connected: StatusBadge(localized("已连接", in: language), tone: .good)
        case .connecting: StatusBadge(localized("正在连接", in: language), tone: .warning)
        case .waitingToReconnect: StatusBadge(localized("已断开，稍后重连", in: language), tone: .warning)
        case .stopped: StatusBadge(localized("未连接", in: language), tone: .neutral)
        case .unauthorized: StatusBadge(localized("授权已失效", in: language), tone: .bad)
        }
    }

    /// VoLTE 注册状态。
    static func volte(_ registered: Bool?, in language: AppLanguage = .current) -> StatusBadge {
        switch registered {
        case true?: StatusBadge(localized("已注册", in: language), tone: .good)
        case false?: StatusBadge(localized("未注册", in: language), tone: .bad)
        case nil: StatusBadge(localized("未知", in: language), tone: .neutral)
        }
    }
}

/// 列表顶部的一行异常提示（模块离线、断线、同步失败、打不了电话）。信息、电话两个列表共用，
/// 只在有异常时放进列表，正常时不占地方。标题、说明和按钮文字原样显示，调用方传按界面语言取好的文案。
struct ListNoticeRow: View {
    let systemImage: String
    let tint: Color
    let title: String
    let detail: String
    var action: (title: String, perform: () -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(tint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let action {
                Button(action.title, action: action.perform)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .selectionDisabled()
    }
}

extension ListNoticeRow {
    /// 模块离线。两个列表用同一个图标和标题，说明按各自的影响写。
    static func modemOffline(detail: String) -> ListNoticeRow {
        ListNoticeRow(systemImage: "antenna.radiowaves.left.and.right.slash", tint: .red, title: localized("家里的模块离线"), detail: detail)
    }
}

/// 常用的空状态。都是系统的 `ContentUnavailableView`。
struct EmptyStateView: View {
    enum Kind {
        case noThreads
        case noCalls
        case noThreadSelected
        case noCallSelected
        /// 搜索无结果。
        case search(String)
        /// 还没连上网关、没有任何数据时。
        case offline
    }

    let kind: Kind

    init(_ kind: Kind) {
        self.kind = kind
    }

    var body: some View {
        switch kind {
        case .noThreads:
            ContentUnavailableView("没有信息", systemImage: "message", description: Text("这张卡收到的短信会显示在这里。"))
        case .noCalls:
            ContentUnavailableView("没有通话记录", systemImage: "phone", description: Text("这张卡的来电和去电会显示在这里。"))
        case .noThreadSelected:
            ContentUnavailableView("未选择对话", systemImage: "bubble.left.and.bubble.right", description: Text("从左侧选择一个对话。"))
        case .noCallSelected:
            ContentUnavailableView("未选择通话", systemImage: "phone", description: Text("从左侧选择一条通话记录。"))
        case .search(let query):
            ContentUnavailableView.search(text: query)
        case .offline:
            ContentUnavailableView("连不上网关", systemImage: "wifi.exclamationmark", description: Text("检查网络，或稍后再试。"))
        }
    }
}

#Preview("状态") {
    List {
        Section("信号") {
            ForEach([nil, 0, 1, 3, 5], id: \.self) { bars in
                LabeledContent(bars.map { "\($0) 格" } ?? "未知") { SignalBarsView(bars: bars) }
            }
        }
        Section("标签") {
            StatusBadge.modem(ModemStatus(online: true, imsRegistered: true))
            StatusBadge.modem(ModemStatus(online: false))
            StatusBadge.connection(.waitingToReconnect(retryIn: .seconds(4)))
            StatusBadge.volte(false)
        }
    }
}

#Preview("空状态") {
    EmptyStateView(.noThreads)
}
