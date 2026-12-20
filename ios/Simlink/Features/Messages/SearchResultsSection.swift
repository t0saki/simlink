import SimlinkCore
import SimlinkStore
import SwiftUI
import os

/// 搜索时的列表内容：按姓名 / 号码匹配的会话，加上正文命中的消息（由 `MessageSearch` 查好传进来）。
struct SearchResultsSection: View {
    let query: String
    let threads: [ThreadSummary]
    let messageHits: [Message]
    /// 已经查完的关键字；和 query 相同说明结果是新的（用来决定显不显示"无结果"）。
    let searchedQuery: String?

    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory

    var body: some View {
        let matched = matchingThreads
        Group {
            if !matched.isEmpty {
                Section("对话") {
                    ForEach(matched) { thread in
                        ThreadRow(thread)
                            .tag(MessagesRoute.thread(thread.peer))
                    }
                }
            }
            if !messageHits.isEmpty {
                Section("信息") {
                    ForEach(messageHits) { message in
                        Button {
                            navigation.openThread(message.peer, focusing: message.id)
                        } label: {
                            MessageHitRow(message: message, query: query)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if searchedQuery == query, matched.isEmpty, messageHits.isEmpty {
                EmptyStateView(.search(query))
                    .listRowSeparator(.hidden)
            }
        }
    }

    private var matchingThreads: [ThreadSummary] {
        let lowered = query.lowercased()
        let digits = query.filter(\.isASCII).filter(\.isNumber)
        return threads.filter { thread in
            if directory.displayName(for: thread.peer).lowercased().contains(lowered) { return true }
            if thread.peer.lowercased().contains(lowered) { return true }
            // 输入"138 0013"这类带空格的号码片段也能命中。
            if digits.count >= 3, query.allSatisfy({ $0.isNumber || $0 == " " || $0 == "-" || $0 == "+" }) {
                return thread.peer.contains(digits)
            }
            return false
        }
    }
}

private struct MessageHitRow: View {
    let message: Message
    let query: String

    @Environment(PeerDirectory.self) private var directory

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            PeerAvatar(peer: message.peer, size: 36)
                .padding(.leading, 17)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(directory.displayName(for: message.peer))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(AppFormat.listTimestamp(message.date))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text(MessageText.highlighted(
                    (message.isIncoming ? "" : localized("我：")) + MessageText.snippet(message.body, around: query),
                    matching: query))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint("打开对话并定位到这条信息")
    }
}

/// 按正文搜消息。挂在 List 本身上：挂在 Section/Group 上的 task 在没有行时不会运行。
struct MessageSearch: ViewModifier {
    let query: String
    @Binding var hits: [Message]
    @Binding var searchedQuery: String?

    @Environment(Session.self) private var session

    func body(content: Content) -> some View {
        content.task(id: query) {
            guard !query.isEmpty else {
                hits = []
                searchedQuery = nil
                return
            }
            // 打字时不要每个字都查库。
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            do {
                hits = try await session.database.searchMessages(query, limit: 50)
            } catch {
                AppLog.app.error("搜索失败：\(String(describing: error), privacy: .public)")
                hits = []
            }
            searchedQuery = query
        }
    }
}
