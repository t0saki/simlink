import SimlinkCore
import SimlinkStore
import SwiftUI
import UIKit
import os

/// 对话页（分栏的右栏 / 单栏时推入的页面）。
struct ConversationView: View {
    let peer: PeerID

    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isSplitLayout) private var isSplitLayout

    private let ui = MessagesUIState.shared

    // 以下都是这一页的瞬时状态（数据缓存、滚动位置），不是导航或草稿，重建时丢了也无妨。
    @State private var items: [MessageItem] = []
    @State private var isLoaded = false
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var isNearBottom = true
    /// 刚点了发送：等新消息入库后滚到底，不管当时在哪。
    @State private var scrollAfterSend = false
    @State private var isVisible = false
    /// 正文里点了的电话号码，等用户选"呼叫 / 发信息 / 复制"。
    @State private var tappedNumber: String?
    /// 从搜索结果进来时短暂高亮的那条。
    @State private var highlightedID: String?

    private var peerInfo: Peer { Peer(peer) }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    let previous = index > 0 ? items[index - 1].message : nil
                    let startsSection = previous.map {
                        item.message.date.timeIntervalSince($0.date) > AppFormat.sectionGap
                    } ?? true
                    // 时间标题和气泡包成一个滚动目标，按消息 id 滚动时才有唯一的落点。
                    VStack(spacing: 0) {
                        if startsSection {
                            ConversationTimeHeader(date: item.message.date)
                        }
                        MessageBubbleRow(
                            item: item,
                            isLastOutgoing: item.id == lastOutgoingID,
                            senderName: directory.displayName(for: peer),
                            isHighlighted: highlightedID == item.id,
                            showsFailedActions: binding(for: item.id, in: \.pendingFailedMessageID),
                            confirmsDeletion: binding(for: item.id, in: \.pendingMessageDeletion),
                            onRetry: { retry(item.message) },
                            onSelectText: { ui.selectingText = item.message.body },
                            onDelete: { delete(item.message) }
                        )
                        .padding(.top, startsSection ? 0 : (previous?.direction == item.message.direction ? 3 : 10))
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.visibleRect.maxY >= geometry.contentSize.height - 60
        } action: { _, nearBottom in
            isNearBottom = nearBottom
        }
        .overlay {
            if isLoaded, items.isEmpty {
                Text(peerInfo.hasDialableNumber ? "新信息" : "没有信息")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .safeAreaBar(edge: .bottom) {
            // 看起来收不到短信的号码照样给输入框（输入框上方有提示），只有根本没有号码的才不给。
            if peerInfo.hasDialableNumber {
                ComposerBar(peer: peer) { scrollAfterSend = true }
            } else {
                NotTextableBar(peer: peer)
            }
        }
        .navigationTitle(directory.displayName(for: peer))
        .navigationSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        // 单栏时像系统"信息"一样让输入栏贴底；两栏时 tab 栏在顶部/侧边，不能藏。
        .toolbar(isSplitLayout ? .automatic : .hidden, for: .tabBar)
        .toolbar {
            // 能不能打通只是推测，拨出时由统一入口提示；没有号码的才不给按钮。
            if peerInfo.hasDialableNumber {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        MessagesActions.call(peer, session: session, navigation: navigation)
                    } label: {
                        Label("呼叫", systemImage: "phone")
                    }
                }
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            if let number = MessageText.phoneNumber(from: url) {
                tappedNumber = number
                return .handled
            }
            return .systemAction
        })
        .task(id: peer) { await observeMessages() }
        .onChange(of: items.last?.id) { _, _ in
            if !focusPendingMessage() { followNewMessages() }
        }
        // 同一个会话已经开着时从搜索结果再点进来，视图不会重建。
        .onChange(of: navigation.focusedMessageID) { _, _ in _ = focusPendingMessage() }
        .onChange(of: ui.scrollToTopRequest) { _, _ in
            withAnimation { position.scrollTo(edge: .top) }
        }
        .onAppear {
            isVisible = true
            markReadIfNeeded()
        }
        .onDisappear { isVisible = false }
        .onChange(of: scenePhase) { _, _ in markReadIfNeeded() }
        .onChange(of: navigation.selectedTab) { _, _ in markReadIfNeeded() }
        // 全屏通话收起或结束后，补标通话期间到的信息。
        .onChange(of: navigation.isCallCoveringScreen(in: session)) { _, _ in markReadIfNeeded() }
        .confirmationDialog(
            tappedNumber.map { Peer(PeerInput.normalize($0)).displayNumber } ?? "",
            isPresented: Binding(get: { tappedNumber != nil }, set: { if !$0 { tappedNumber = nil } }),
            titleVisibility: .visible,
            presenting: tappedNumber
        ) { number in
            numberActions(number)
        }
        .sheet(isPresented: Binding(
            get: { ui.selectingText != nil && isVisible },
            set: { if !$0 { ui.selectingText = nil } })
        ) {
            SelectTextSheet(text: ui.selectingText ?? "")
        }
    }

    // MARK: - 数据

    private var lastOutgoingID: String? {
        items.last { !$0.message.isIncoming }?.id
    }

    /// 有联系人姓名时，副标题显示号码。
    private var subtitle: String {
        directory.contactName(for: peer) != nil ? peerInfo.displayNumber : ""
    }

    private func observeMessages() async {
        do {
            for try await messages in session.database.observeMessages(peer: peer) {
                // 识别验证码、链接放到后台，长会话也不卡主线程。
                let built = await Task.detached(priority: .userInitiated) { MessageItem.build(messages) }.value
                items = built
                isLoaded = true
                markReadIfNeeded()
            }
        } catch is CancellationError {
        } catch {
            AppLog.app.error("观察消息失败：\(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - 滚动

    private func followNewMessages() {
        // 用户在往上翻旧消息时不打扰；自己刚发的或本来就在底部时跟随。正高亮搜索命中时也不跳走。
        guard scrollAfterSend || (isNearBottom && highlightedID == nil) else { return }
        scrollAfterSend = false
        withAnimation(.snappy) { position.scrollTo(edge: .bottom) }
    }

    /// 有待定位的搜索命中、而且已经载入：滚过去并短暂高亮。返回是否处理了。
    private func focusPendingMessage() -> Bool {
        guard let target = navigation.focusedMessageID, items.contains(where: { $0.id == target }) else { return false }
        navigation.focusedMessageID = nil
        highlightedID = target
        position.scrollTo(id: target, anchor: .center)
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard highlightedID == target else { return }
            withAnimation(.easeOut(duration: 0.6)) { highlightedID = nil }
        }
        return true
    }

    /// `MessagesUIState` 里"等用户处理的那条消息"的开关绑定。
    private func binding(for id: String, in keyPath: ReferenceWritableKeyPath<MessagesUIState, String?>) -> Binding<Bool> {
        Binding(
            get: { ui[keyPath: keyPath] == id },
            set: { shown in
                if shown {
                    ui[keyPath: keyPath] = id
                } else if ui[keyPath: keyPath] == id {
                    ui[keyPath: keyPath] = nil
                }
            })
    }

    // MARK: - 已读

    /// 对话真的在屏幕上（app 在前台、对话在最上层、没被全屏通话盖住）时，把来信标为已读。
    private func markReadIfNeeded() {
        guard isVisible, scenePhase == .active, navigation.isShowingThread(peer),
              !navigation.isCallCoveringScreen(in: session),
              items.contains(where: { $0.message.isIncoming && !$0.message.isRead }) else { return }
        let messages = session.messages
        let peer = peer
        // 本地立即生效，联网在后台，不阻塞界面。
        Task { try? await messages.markThreadRead(peer: peer) }
    }

    // MARK: - 操作

    private func retry(_ message: Message) {
        scrollAfterSend = true
        MessagesActions.retry(message, session: session, app: app)
    }

    private func delete(_ message: Message) {
        let messages = session.messages
        Task { try? await messages.deleteMessage(id: message.id) }
    }

    @ViewBuilder
    private func numberActions(_ number: String) -> some View {
        let normalized = PeerInput.normalize(number)
        let target = Peer(normalized)
        if target.hasDialableNumber {
            Button("用这张卡呼叫") {
                MessagesActions.call(normalized, session: session, navigation: navigation)
            }
        }
        if target.hasDialableNumber, normalized != peer {
            Button("发信息") { navigation.openThread(normalized) }
        }
        Button("复制号码") { Clipboard.copy(number) }
        Button("取消", role: .cancel) {}
    }
}

/// "选择文本"：用系统的文本视图，可以任意选取一段复制。
private struct SelectTextSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SelectableText(text: text)
                .navigationTitle("选择文本")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct SelectableText: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 16, left: 12, bottom: 16, right: 12)
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }
}
