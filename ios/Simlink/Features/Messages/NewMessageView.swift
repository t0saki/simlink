import SimlinkCore
import SimlinkStore
import SwiftUI
import os

/// 写新信息：先确定收件人，然后进入该号码的对话页（已有会话就是那个会话）。
///
/// 收件人输入框绑 `session.drafts.newMessageRecipient`，折叠/展开时不丢。
struct NewMessageView: View {
    let threads: [ThreadSummary]

    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(PeerDirectory.self) private var directory
    @Environment(\.isSplitLayout) private var isSplitLayout

    /// 通讯录的缓存（只在有权限时读一次）。
    /// 通讯录号码列表由 `PeerDirectory` 统一读取（和姓名索引同一次遍历）。
    private var contacts: [ContactNumber] { directory.contactNumbers }
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        @Bindable var drafts = session.drafts
        let query = drafts.newMessageRecipient.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed = typedRecipient(query)
        List {
            Section {
                HStack(spacing: 8) {
                    Text("收件人：")
                        .foregroundStyle(.secondary)
                    TextField(directory.canReadContacts ? "姓名或号码" : "号码", text: $drafts.newMessageRecipient)
                        .focused($isFieldFocused)
                        .textContentType(.telephoneNumber)
                        // 没有通讯录权限时只能输号码，直接给拨号键盘。
                        .keyboardType(directory.canReadContacts ? .default : .phonePad)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.next)
                        .onSubmit {
                            if let typed, Peer(typed).hasDialableNumber { open(typed) }
                        }
                }
            } footer: {
                if !directory.canReadContacts {
                    Text("在“设置”里允许访问通讯录后，可以按姓名查找联系人。")
                }
            }

            if let typed {
                Section {
                    let target = Peer(typed)
                    Button {
                        open(typed)
                    } label: {
                        HStack(spacing: 12) {
                            PeerAvatar(peer: typed, size: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(directory.displayName(for: typed))
                                    .foregroundStyle(target.hasDialableNumber ? Color.primary : Color.secondary)
                                Text(target.hasDialableNumber ? "发信息给 \(target.displayNumber)" : "这个号码不能接收短信")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                // 规则猜的"收不到"只提醒，照样可以选。
                                if let note = ComposerBar.recipientNote(for: target) {
                                    Text(note)
                                        .font(.footnote)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    .disabled(!target.hasDialableNumber)
                }
            }

            let threadMatches = matchingThreads(query)
            if !threadMatches.isEmpty {
                Section(query.isEmpty ? "最近" : "对话") {
                    ForEach(threadMatches, id: \.self) { peer in
                        Button { open(peer) } label: { PeerLine(peer: peer) }
                    }
                }
            }

            let contactMatches = matchingContacts(query)
            if !contactMatches.isEmpty {
                Section("联系人") {
                    ForEach(contactMatches) { entry in
                        Button { open(entry.peer) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name).foregroundStyle(Color.primary)
                                Text("\(entry.label.map { "\($0) " } ?? "")\(Peer(entry.peer).displayNumber)")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                if let note = ComposerBar.recipientNote(for: Peer(entry.peer)) {
                                    Text(note)
                                        .font(.footnote)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                        .disabled(!Peer(entry.peer).hasDialableNumber)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("新信息")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isSplitLayout {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { navigation.messagesRoute = nil }
                }
            }
        }
        .onAppear { isFieldFocused = true }
    }

    // MARK: - 匹配

    /// 输入看起来是号码时，规范化后的结果。
    private func typedRecipient(_ query: String) -> PeerID? {
        let digits = query.filter(\.isASCII).filter(\.isNumber)
        guard digits.count >= 3,
              query.allSatisfy({ $0.isASCII && ($0.isNumber || " +-()".contains($0)) }) else { return nil }
        let peer = PeerInput.normalize(query)
        return peer.isEmpty ? nil : peer
    }

    private func matchingThreads(_ query: String) -> [PeerID] {
        let textable = threads.map(\.peer).filter { Peer($0).hasDialableNumber }
        guard !query.isEmpty else { return Array(textable.prefix(6)) }
        let lowered = query.lowercased()
        let digits = query.filter(\.isASCII).filter(\.isNumber)
        let typed = typedRecipient(query)
        return textable.filter { peer in
            guard peer != typed else { return false }
            if directory.displayName(for: peer).lowercased().contains(lowered) { return true }
            return digits.count >= 3 && peer.contains(digits)
        }
    }

    private func matchingContacts(_ query: String) -> [ContactNumber] {
        guard !query.isEmpty else { return [] }
        let lowered = query.lowercased()
        let digits = query.filter(\.isASCII).filter(\.isNumber)
        return Array(contacts.filter { entry in
            if entry.name.lowercased().contains(lowered) { return true }
            return digits.count >= 3 && entry.digits.contains(digits)
        }.prefix(30))
    }

    private func open(_ peer: PeerID) {
        guard Peer(peer).hasDialableNumber else { return }
        session.drafts.newMessageRecipient = ""
        navigation.openThread(peer)
    }
}

/// 一个号码：头像 + 名字 + 号码（有联系人时）。
private struct PeerLine: View {
    let peer: PeerID
    @Environment(PeerDirectory.self) private var directory

    var body: some View {
        HStack(spacing: 12) {
            PeerAvatar(peer: peer, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(directory.displayName(for: peer)).foregroundStyle(Color.primary)
                if directory.contactName(for: peer) != nil {
                    Text(Peer(peer).displayNumber)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
