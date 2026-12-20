import Observation
import SimlinkStore
import SwiftUI
import os

/// 会话草稿的内存缓存，写库带防抖。
///
/// 输入框直接绑这里（`binding(for:)`），而不是视图的 `@State`：
/// 折叠/展开重建视图时文字不丢，app 被杀也能从库里恢复。
@MainActor
@Observable
final class DraftStore {
    private var texts: [PeerID: String] = [:]

    /// "新信息"页还没确定收件人时的输入。只在内存里，不落库。
    var newMessageRecipient = ""
    var newMessageBody = ""

    @ObservationIgnored private let database: AppDatabase
    @ObservationIgnored private var requested: Set<PeerID> = []
    @ObservationIgnored private var pendingSaves: [PeerID: Task<Void, Never>] = [:]
    @ObservationIgnored private let saveDelay: Duration
    /// 解除配对后为 true：库马上要清空，之后的输入不再落库。
    @ObservationIgnored private var isClosed = false

    init(database: AppDatabase, saveDelay: Duration = .milliseconds(600)) {
        self.database = database
        self.saveDelay = saveDelay
    }

    /// 当前草稿。第一次访问某个会话时从库里异步载入。
    func text(for peer: PeerID) -> String {
        if !requested.contains(peer) { load(peer) }
        return texts[peer] ?? ""
    }

    func setText(_ text: String, for peer: PeerID) {
        requested.insert(peer)
        guard texts[peer] != text else { return }
        texts[peer] = text
        scheduleSave(peer)
    }

    func binding(for peer: PeerID) -> Binding<String> {
        Binding(get: { self.text(for: peer) }, set: { self.setText($0, for: peer) })
    }

    /// 发送成功后清空，立即写库。
    func clear(_ peer: PeerID) {
        requested.insert(peer)
        texts[peer] = ""
        pendingSaves.removeValue(forKey: peer)?.cancel()
        guard !isClosed else { return }
        let database = database
        Task { try? await database.setDraft("", for: peer) }
    }

    /// 把没能发出的文字放回会话的草稿，立即写库。已有草稿时接在后面，不覆盖。
    /// 通知上回复时没写进库的（太长、库出错）用这个保住，打开会话就在输入框里。
    func keep(_ text: String, for peer: PeerID) async {
        guard !isClosed else { return }
        // 还没载入过：先读库里的草稿，免得之后的载入因为内存里已有内容而被丢掉。
        let stored: String? = texts[peer] == nil ? try? await database.draft(for: peer) : nil
        requested.insert(peer)
        let existing = texts[peer] ?? stored ?? ""
        texts[peer] = existing.isEmpty ? text : existing + "\n" + text
        pendingSaves.removeValue(forKey: peer)?.cancel()
        await persist(peer)
    }

    /// 写完防抖中的草稿后停止落库（解除配对、清库前调用）。
    func close() async {
        await flush()
        isClosed = true
    }

    /// 把还在防抖中的草稿立即写库（进后台前调用）。
    func flush() async {
        let peers = Array(pendingSaves.keys)
        for peer in peers {
            pendingSaves.removeValue(forKey: peer)?.cancel()
            await persist(peer)
        }
    }

    // MARK: - 内部

    private func load(_ peer: PeerID) {
        requested.insert(peer)
        let database = database
        Task {
            let stored = try? await database.draft(for: peer)
            // 载入期间用户已经开始输入的话以输入为准。
            if texts[peer] == nil, let stored { texts[peer] = stored }
        }
    }

    private func scheduleSave(_ peer: PeerID) {
        pendingSaves[peer]?.cancel()
        guard !isClosed else { return }
        let delay = saveDelay
        pendingSaves[peer] = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            pendingSaves[peer] = nil
            await persist(peer)
        }
    }

    private func persist(_ peer: PeerID) async {
        guard !isClosed else { return }
        do {
            try await database.setDraft(texts[peer] ?? "", for: peer)
        } catch {
            AppLog.app.error("保存草稿失败")
        }
    }
}
