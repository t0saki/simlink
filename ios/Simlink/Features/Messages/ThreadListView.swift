import SimlinkCalls
import SimlinkCore
import SimlinkStore
import SwiftUI
import os

/// 会话列表（分栏的左栏 / 单栏时的首页）。
struct ThreadListView: View {
    let threads: [ThreadSummary]
    let isLoaded: Bool

    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory

    private let ui = MessagesUIState.shared
    /// 断线持续了一阵才提示，免得每次进前台都闪一下"正在连接"。瞬时展示状态。
    @State private var connectionTroubleConfirmed = false
    /// 正文搜索的结果缓存。
    @State private var messageHits: [Message] = []
    @State private var searchedQuery: String?

    var body: some View {
        @Bindable var navigation = navigation
        @Bindable var ui = ui
        let query = ui.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        List(selection: $navigation.messagesRoute) {
            if let issue = ListIssue.current(session: session, connectionTroubleConfirmed: connectionTroubleConfirmed) {
                ListStatusRow(issue: issue)
            }
            if query.isEmpty {
                Section { threadRows }
                    .listSectionSeparator(.hidden, edges: .top)
            } else {
                SearchResultsSection(
                    query: query, threads: threads, messageHits: messageHits, searchedQuery: searchedQuery)
            }
        }
        .listStyle(.plain)
        .modifier(MessageSearch(query: query, hits: $messageHits, searchedQuery: $searchedQuery))
        .overlay {
            if isLoaded, query.isEmpty, threads.isEmpty, newRows.isEmpty, !navigation.isComposing {
                EmptyStateView(.noThreads)
            }
        }
        .navigationTitle("信息")
        .searchable(text: $ui.searchText, prompt: "搜索")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    navigation.messagesRoute = .compose
                } label: {
                    Label("新信息", systemImage: "square.and.pencil")
                }
            }
        }
        .refreshable { await session.syncNow() }
        .task(id: ListIssue.isConnectionTroubled(session)) {
            guard ListIssue.isConnectionTroubled(session) else {
                connectionTroubleConfirmed = false
                return
            }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { connectionTroubleConfirmed = true }
        }
    }

    // MARK: - 行

    /// 不在数据层会话列表里的会话：正在写的新信息、开了对话还没发出第一条的号码。
    private var newRows: [PeerID] {
        let existing = Set(threads.map(\.peer))
        var peers = ui.draftOnlyPeers.filter { !existing.contains($0) }
        if let selected = navigation.selectedThread, !existing.contains(selected), !peers.contains(selected) {
            peers.insert(selected, at: 0)
        }
        return peers
    }

    @ViewBuilder
    private var threadRows: some View {
        if navigation.isComposing {
            HStack(spacing: 12) {
                Image(systemName: "square.and.pencil")
                    .font(.title3)
                    .frame(width: 61, alignment: .trailing)
                Text("新信息").font(.headline)
            }
            .padding(.vertical, 10)
            .tag(MessagesRoute.compose)
        }
        ForEach(newRows, id: \.self) { peer in
            ThreadRow(peer: peer, lastMessage: nil, draft: session.drafts.text(for: peer))
                .tag(MessagesRoute.thread(peer))
                .swipeActions(edge: .trailing) {
                    Button("删除", systemImage: "trash", role: .destructive) { discardNewThread(peer) }
                }
                .contextMenu {
                    Button("删除草稿", systemImage: "trash", role: .destructive) { discardNewThread(peer) }
                }
        }
        ForEach(threads) { thread in
            ThreadRow(thread)
                .tag(MessagesRoute.thread(thread.peer))
                .swipeActions(edge: .trailing) {
                    Button("删除", systemImage: "trash", role: .destructive) {
                        ui.pendingThreadDeletion = thread.peer
                    }
                }
                .swipeActions(edge: .leading) {
                    if thread.unreadCount > 0 {
                        Button("已读", systemImage: "envelope.open") { markRead(thread.peer) }
                            .tint(.accentColor)
                    }
                }
                .contextMenu { menu(for: thread) }
                .modifier(DeleteThreadConfirmation(peer: thread.peer))
        }
    }

    @ViewBuilder
    private func menu(for thread: ThreadSummary) -> some View {
        if let code = VerificationCode.detect(in: thread.lastMessage.body), thread.lastMessage.isIncoming {
            Button("复制\(code.kind.label) \(code.code)", systemImage: "doc.on.doc") { ThreadRow.copy(code) }
        }
        if thread.unreadCount > 0 {
            Button("标为已读", systemImage: "envelope.open") { markRead(thread.peer) }
        }
        if Peer(thread.peer).hasDialableNumber {
            Button("呼叫", systemImage: "phone") { call(thread.peer) }
        }
        Divider()
        Button("删除对话", systemImage: "trash", role: .destructive) {
            ui.pendingThreadDeletion = thread.peer
        }
    }

    // MARK: - 操作

    private func markRead(_ peer: PeerID) {
        let messages = session.messages
        // 先改本地再联网，界面不等网络。
        Task { try? await messages.markThreadRead(peer: peer) }
    }

    private func discardNewThread(_ peer: PeerID) {
        if navigation.selectedThread == peer { navigation.selectedThread = nil }
        session.drafts.clear(peer)
        ui.forgetDraftOnly(peer)
    }

    private func call(_ peer: PeerID) {
        MessagesActions.call(peer, session: session, navigation: navigation)
    }
}

/// 列表和对话页共用的几个操作。
enum MessagesActions {
    static func deleteThread(_ peer: PeerID, session: Session, navigation: AppNavigation) {
        // 正打开着的会话被删了：右栏回到空状态，单栏退回列表。
        if navigation.selectedThread == peer { navigation.selectedThread = nil }
        MessagesUIState.shared.forgetDraftOnly(peer)
        session.drafts.clear(peer)
        let messages = session.messages
        Task {
            do {
                try await messages.deleteThread(peer: peer)
            } catch {
                AppLog.app.error("删除会话失败：\(String(describing: error), privacy: .public)")
            }
        }
    }

    /// 重发一条失败的消息。界面不等网络。
    static func retry(_ message: Message, session: Session, app: AppModel) {
        let messages = session.messages
        Task {
            do {
                if message.isUnconfirmed {
                    // 没送到网关的：原幂等键重发，本地行立即变回"等待发送"。
                    _ = try await messages.retry(messageID: message.id)
                } else {
                    // 网关受理后模块发送失败的：作为新消息发出，旧的立即删掉，免得两条并存等网络
                    // （MessageService.retry 要等新消息有结果才删旧的）。
                    _ = try await messages.enqueue(to: message.peer, body: message.body)
                    try await messages.deleteMessage(id: message.id)
                }
            } catch {
                app.notice = AppModel.Notice(title: localized("无法重新发送"), message: MessagesErrorText.compose(error))
            }
        }
    }

    /// 走电话功能的统一入口：被拦下时（紧急号码、模块离线、正在通话）由通话窗口弹出统一的说明。
    static func call(_ peer: PeerID, session: Session, navigation: AppNavigation) {
        navigation.placeCall(to: peer, in: session)
    }
}

/// 删除会话的二次确认。挂在对应的行上，iPad / 两栏时弹出框指向这一行。
private struct DeleteThreadConfirmation: ViewModifier {
    let peer: PeerID

    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory

    func body(content: Content) -> some View {
        let ui = MessagesUIState.shared
        content.confirmationDialog(
            "删除对话？",
            isPresented: Binding(
                get: { ui.pendingThreadDeletion == peer },
                set: { if !$0, ui.pendingThreadDeletion == peer { ui.pendingThreadDeletion = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                MessagesActions.deleteThread(peer, session: session, navigation: navigation)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("与“\(directory.displayName(for: peer))”的全部信息会从这台设备和网关上删除，无法恢复。")
        }
    }
}

// MARK: - 顶部状态提示

/// 列表顶部的异常：模块离线 / 没连上网关 / 同步失败。
enum ListIssue: Equatable {
    case modemOffline
    case disconnected
    case syncFailed(String)

    /// - Parameter connectionTroubleConfirmed: 断线已持续一阵（刚进前台时总会先"正在连接"一下，不提示）。
    @MainActor
    static func current(session: Session, connectionTroubleConfirmed: Bool) -> ListIssue? {
        if let modem = session.modemStatus, !modem.online { return .modemOffline }
        if connectionTroubleConfirmed { return .disconnected }
        if case .failed(let error) = session.syncState { return .syncFailed(ErrorText.describe(error)) }
        return nil
    }

    @MainActor
    static func isConnectionTroubled(_ session: Session) -> Bool {
        switch session.connectionState {
        case .connecting, .waitingToReconnect: true
        case .connected, .stopped, .unauthorized: false
        }
    }
}

/// 列表顶部的一行异常提示。
private struct ListStatusRow: View {
    let issue: ListIssue
    @Environment(Session.self) private var session

    var body: some View {
        switch issue {
        case .modemOffline:
            ListNoticeRow.modemOffline(detail: localized("暂时收不到新短信，发出的短信会失败。"))
        case .disconnected:
            ListNoticeRow(
                systemImage: "wifi.exclamationmark", tint: .orange,
                title: localized("未连上网关，正在重连…"),
                detail: localized("新短信可能会晚一些到。"),
                action: (localized("重试"), { session.events.reconnectNow() }))
        case .syncFailed(let reason):
            ListNoticeRow(
                systemImage: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90", tint: .orange,
                title: localized("同步失败"),
                detail: reason,
                action: (localized("重试"), { Task { await session.syncNow() } }))
        }
    }
}
