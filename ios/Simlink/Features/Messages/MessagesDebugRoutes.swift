#if DEBUG
import Foundation
import SimlinkCore
import SimlinkStore

/// 信息功能自己的调试深链（`simlink://debug/<…>`）。壳层没认出的路径会先转到这里。返回 true 表示已处理。
///
///   simlink://debug/send?peer=<p>&body=<文字>        像点了发送一样发出（不经过输入框）
///   simlink://debug/draft?peer=<p>&text=<文字>[&repeat=N]  写草稿，并打开该会话
///   simlink://debug/search?q=<词>                     信息 tab 里搜索（q 为空即清除）
///   simlink://debug/retry?peer=<p>                    对该会话最后一条失败消息弹"重试 / 删除"
///   simlink://debug/retry-now?peer=<p>                直接重发该会话最后一条失败消息（等同在弹框里点"重新发送"）
///   simlink://debug/delete-thread?peer=<p>[&confirm=1] 弹删除会话的确认（confirm=1 直接删）
///   simlink://debug/read?peer=<p>                     标为已读
///   simlink://debug/select-text?peer=<p>              对最后一条消息打开"选择文本"
///   simlink://debug/home                              回到会话列表（清掉选中）
///   simlink://debug/press-send                        按一下当前对话页的发送按钮
///   simlink://debug/scroll-top                        对话页滚到顶部
///   simlink://debug/recipient?text=<文字>             新信息页的收件人输入
enum MessagesDebugRoutes {
    static func handle(_ route: DebugRoute) -> Bool {
        let navigation = route.navigation
        let ui = MessagesUIState.shared
        switch route.path.first {
        case "send":
            guard let session = route.session, let peer = route.peer(), let body = route["body"] else { return false }
            navigation.openThread(peer)
            Task { _ = try? await session.messages.enqueue(to: peer, body: body) }
        case "draft":
            guard let session = route.session, let peer = route.peer() else { return false }
            navigation.openThread(peer)
            // repeat=N：把 text 重复 N 次（深链长度有限，测超长用）。
            let count = route["repeat"].flatMap(Int.init) ?? 1
            session.drafts.setText(String(repeating: route["text"] ?? "", count: max(1, count)), for: peer)
        case "search":
            navigation.selectedTab = .messages
            ui.searchText = route["q"] ?? ""
        case "retry":
            guard let session = route.session, let peer = route.peer() else { return false }
            navigation.openThread(peer)
            Task {
                let messages = (try? await session.database.messages(peer: peer)) ?? []
                ui.pendingFailedMessageID = messages.last { $0.status == .failed }?.id
            }
        case "retry-now":
            guard let session = route.session, let peer = route.peer() else { return false }
            navigation.openThread(peer)
            Task {
                let messages = (try? await session.database.messages(peer: peer)) ?? []
                if let failed = messages.last(where: { $0.status == .failed }) {
                    MessagesActions.retry(failed, session: session, app: route.app)
                }
            }
        case "delete-thread":
            guard let peer = route.peer() else { return false }
            if route["confirm"] == "1", let session = route.session {
                // 等同在确认框里点了"删除"。
                MessagesActions.deleteThread(peer, session: session, navigation: navigation)
            } else {
                navigation.selectedTab = .messages
                ui.pendingThreadDeletion = peer
            }
        case "read":
            guard let session = route.session, let peer = route.peer() else { return false }
            Task { try? await session.messages.markThreadRead(peer: peer) }
        case "select-text":
            guard let session = route.session, let peer = route.peer() else { return false }
            navigation.openThread(peer)
            Task {
                let messages = (try? await session.database.messages(peer: peer)) ?? []
                ui.selectingText = messages.last?.body
            }
        case "home":
            navigation.selectedTab = .messages
            navigation.messagesRoute = nil
        case "press-send":
            ui.sendButtonRequest += 1
        case "scroll-top":
            ui.scrollToTopRequest += 1
        case "recipient":
            guard let session = route.session else { return false }
            navigation.compose()
            session.drafts.newMessageRecipient = route["text"] ?? ""
        default:
            return false
        }
        return true
    }
}
#endif
