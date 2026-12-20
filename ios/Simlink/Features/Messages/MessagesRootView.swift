import SimlinkStore
import SwiftUI
import os

/// 信息 tab 的根视图：会话列表 + 对话页（或写新信息）的分栏。
///
/// 选中项只读写 `AppNavigation`（`selectedThread` / `isComposing` / `composeRecipient`），草稿在 `session.drafts`，
/// 所以 Duo 折叠/展开、iPad 分屏重建视图时，打开的会话和输入到一半的字都不丢。
struct MessagesRootView: View {
    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation

    /// 会话列表是观察流的缓存，不是选中状态，放视图里没问题。
    @State private var threads: [ThreadSummary] = []
    @State private var isLoaded = false

    private let ui = MessagesUIState.shared

    var body: some View {
        @Bindable var navigation = navigation
        AdaptiveSplitView(selection: $navigation.messagesRoute) {
            ThreadListView(threads: threads, isLoaded: isLoaded)
        } detail: { route in
            switch route {
            case .compose:
                NewMessageView(threads: threads)
            case .thread(let peer):
                ConversationView(peer: peer)
            }
        } placeholder: {
            EmptyStateView(.noThreadSelected)
        }
        .task(id: ObjectIdentifier(session)) {
            ui.bind(deviceID: session.credentials.deviceID)
            do {
                for try await value in session.database.observeThreads() {
                    threads = value
                    if !isLoaded {
                        isLoaded = true
                        await pruneDraftOnlyPeers()
                    }
                    reconcileDraftOnlyPeers()
                }
            } catch is CancellationError {
            } catch {
                AppLog.app.error("观察会话列表失败：\(String(describing: error), privacy: .public)")
            }
        }
        // 从通话记录等处带着号码来"写信息"：直接进那个号码的对话，少一步。
        .onChange(of: navigation.composeRecipient, initial: true) { _, peer in
            guard let peer else { return }
            navigation.composeRecipient = nil
            if Peer(peer).hasDialableNumber {
                navigation.openThread(peer)
            } else {
                session.drafts.newMessageRecipient = Peer(peer).nationalDigits ?? peer
            }
        }
        .onChange(of: navigation.selectedThread, initial: true) { old, new in
            if let new { rememberIfNew(new) }
            if let old, old != new { scheduleForgetIfEmpty(old) }
        }
    }

    // MARK: - 只有草稿的新会话

    private var threadPeers: Set<PeerID> { Set(threads.map(\.peer)) }

    /// 打开了一个还没有消息的号码：记下来，好让它（和它的草稿）出现在列表里。
    private func rememberIfNew(_ peer: PeerID) {
        guard isLoaded, !threadPeers.contains(peer), Peer(peer).hasDialableNumber else { return }
        ui.rememberDraftOnly(peer)
    }

    /// 离开一个新会话时，如果什么都没写，就不再在列表里留它。
    private func scheduleForgetIfEmpty(_ peer: PeerID) {
        guard ui.draftOnlyPeers.contains(peer) else { return }
        let drafts = session.drafts
        Task {
            // 等草稿的防抖写完再判断。
            try? await Task.sleep(for: .seconds(1))
            guard navigation.selectedThread != peer else { return }
            if drafts.text(for: peer).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ui.forgetDraftOnly(peer)
            }
        }
    }

    /// 发出第一条后它就进了正式的会话列表，不用再单独记。
    private func reconcileDraftOnlyPeers() {
        let existing = threadPeers
        for peer in ui.draftOnlyPeers where existing.contains(peer) {
            ui.forgetDraftOnly(peer)
        }
        if let selected = navigation.selectedThread { rememberIfNew(selected) }
    }

    /// 启动时：库里已经没有草稿的（比如在别处被清掉）就不再显示。
    private func pruneDraftOnlyPeers() async {
        for peer in ui.draftOnlyPeers where peer != navigation.selectedThread {
            let stored = try? await session.database.draft(for: peer)
            if stored?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                ui.forgetDraftOnly(peer)
            }
        }
    }
}
