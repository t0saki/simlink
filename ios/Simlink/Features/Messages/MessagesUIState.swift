import Foundation
import Observation
import SimlinkCore

/// 信息功能自己的界面状态（搜索词、待确认的操作、只有草稿的新会话）。
///
/// 选中哪个会话仍只存在 `AppNavigation`；这里放的是信息功能独有、又不能随视图重建丢掉的东西。
/// app 只有一个 scene，所以用单例；换了一次配对（deviceID 变了）就整体重置。
@MainActor
@Observable
final class MessagesUIState {
    static let shared = MessagesUIState()

    /// 会话列表的搜索词。
    var searchText = ""

    /// 等用户确认删除的会话。
    var pendingThreadDeletion: PeerID?

    /// 对话页里等用户选择"重试 / 删除"的失败消息。
    var pendingFailedMessageID: String?

    /// 对话页里等用户确认删除的单条消息。
    var pendingMessageDeletion: String?

    /// 正在"选择文本"的消息正文。
    var selectingText: String?

    /// 调试深链要求滚到顶部（验证"不在底部时新消息不跟随"）。每次加一触发一次。
    var scrollToTopRequest = 0

    /// 调试深链要求"按一下发送"，走与点按钮完全相同的路径。每次加一触发一次。
    var sendButtonRequest = 0

    /// 开了对话但还没有任何消息的号码。数据层的会话列表只按消息聚合，
    /// 这些号码上的草稿不会出现在列表里，所以由这里补上。只存号码，不存正文（正文在草稿表里）。
    private(set) var draftOnlyPeers: [PeerID] = []

    @ObservationIgnored private var deviceID: String?
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private static let draftPeersKey = "messages.draftOnlyPeers"

    /// 绑定到当前配对。deviceID 变了说明是新配对：清掉上一次的界面状态。
    func bind(deviceID: String) {
        guard self.deviceID != deviceID else { return }
        self.deviceID = deviceID
        clearTransientState()
        let stored = defaults.dictionary(forKey: Self.draftPeersKey)
        draftOnlyPeers = (stored?[deviceID] as? [String]) ?? []
    }

    /// 解除配对、配对失效清库时调用：连同 UserDefaults 里按设备存的号码列表一起清掉，号码不留在备份里。
    func reset() {
        deviceID = nil
        clearTransientState()
        draftOnlyPeers = []
        defaults.removeObject(forKey: Self.draftPeersKey)
    }

    private func clearTransientState() {
        searchText = ""
        pendingThreadDeletion = nil
        pendingFailedMessageID = nil
        pendingMessageDeletion = nil
        selectingText = nil
    }

    func rememberDraftOnly(_ peer: PeerID) {
        guard !peer.isEmpty, !draftOnlyPeers.contains(peer) else { return }
        draftOnlyPeers.insert(peer, at: 0)
        persist()
    }

    func forgetDraftOnly(_ peer: PeerID) {
        guard draftOnlyPeers.contains(peer) else { return }
        draftOnlyPeers.removeAll { $0 == peer }
        persist()
    }

    private func persist() {
        guard let deviceID else { return }
        // 只留当前配对这一份，旧配对的记录顺手丢掉。
        defaults.set([deviceID: draftOnlyPeers], forKey: Self.draftPeersKey)
    }
}

/// 信息 tab 分栏的选中项：写新信息，或某个会话。由 `AppNavigation` 的两个字段派生，自己不存状态。
enum MessagesRoute: Hashable {
    case compose
    case thread(PeerID)
}

extension AppNavigation {
    /// 分栏用的选中项绑定。
    var messagesRoute: MessagesRoute? {
        get {
            if isComposing { return .compose }
            return selectedThread.map(MessagesRoute.thread)
        }
        set {
            switch newValue {
            case nil:
                isComposing = false
                selectedThread = nil
            case .compose:
                selectedThread = nil
                isComposing = true
            case .thread(let peer):
                isComposing = false
                selectedThread = peer
            }
        }
    }

    /// 这个会话此刻是否正显示在屏幕上（不算 app 在后台）。
    func isShowingThread(_ peer: PeerID) -> Bool {
        selectedTab == .messages && !isComposing && selectedThread == peer
    }
}
