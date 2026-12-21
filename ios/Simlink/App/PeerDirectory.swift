import Contacts
import Foundation
import Observation
import SimlinkCore
import UIKit
import os

/// 把号码解析成通讯录里的联系人姓名。
///
/// - 只在用户在设置里主动点了才请求通讯录权限；没权限时一切照常，只是显示号码。
/// - 按号码尾部数字匹配，忽略 `+86`、区号前的 0 和各种分隔符。
/// - 通讯录在 app 外被改了会自动重建索引。
@MainActor
@Observable
final class PeerDirectory {
    private(set) var authorization: CNAuthorizationStatus
    /// 索引里的联系人号码数，设置页显示用。
    private(set) var indexedNumberCount = 0
    /// 全部联系人号码（按通讯录排序），写新信息时选收件人用。没权限时为空。
    private(set) var contactNumbers: [ContactNumber] = []

    private var index = ContactIndex()

    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var changeObserver: (any NSObjectProtocol)?

    init(loadContacts: Bool = true) {
        authorization = CNContactStore.authorizationStatus(for: .contacts)
        guard loadContacts else { return }
        changeObserver = NotificationCenter.default.addObserver(
            forName: .CNContactStoreDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        if canReadContacts { reload() }
    }

    /// 预览用：直接给定 号码 → 姓名。
    init(previewContacts: [String: String]) {
        authorization = .authorized
        var index = ContactIndex()
        for (number, name) in previewContacts { index.add(number: number, name: name) }
        self.index = index
        indexedNumberCount = previewContacts.count
    }

    // MARK: - 查询

    /// 界面上显示的名字：有联系人用姓名，否则用 `Peer.displayNumber`。
    func displayName(for peer: PeerID) -> String {
        contactName(for: peer) ?? Peer(peer).displayNumber
    }

    /// 联系人姓名；不是号码、没权限或没匹配上时为 nil。
    func contactName(for peer: PeerID) -> String? {
        switch Peer(peer).kind {
        case .alphanumeric, .hidden: return nil
        default: return index.name(for: peer)
        }
    }

    // MARK: - 权限

    var canReadContacts: Bool {
        authorization == .authorized || authorization == .limited
    }

    /// 只在用户点"允许访问通讯录"时调用。返回是否已获授权。
    @discardableResult
    func requestAccess() async -> Bool {
        let granted = (try? await CNContactStore().requestAccess(for: .contacts)) ?? false
        refreshAuthorization()
        return granted
    }

    /// 回到前台时调用：用户可能刚在系统设置里改了权限。
    func refreshAuthorization() {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard status != authorization else { return }
        authorization = status
        if canReadContacts {
            reload()
        } else {
            index = ContactIndex()
            indexedNumberCount = 0
            contactNumbers = []
        }
    }

    /// 打开系统设置里本 app 的页面（权限被拒后只能去那里改）。
    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    // MARK: - 索引

    private func reload() {
        guard canReadContacts else { return }
        reloadTask?.cancel()
        reloadTask = Task {
            let (built, numbers) = await Task.detached(priority: .utility) { ContactIndex.loadFromContacts() }.value
            guard !Task.isCancelled else { return }
            index = built
            indexedNumberCount = built.count
            contactNumbers = numbers
        }
    }
}

/// 号码 → 姓名的索引。精确匹配规范化后的号码，匹配不上再按尾部 7 位以上做后缀匹配。
nonisolated struct ContactIndex: Sendable {
    private var exact: [String: String] = [:]
    /// 按后 7 位分桶，桶里是 (规范化号码, 姓名)。
    private var bySuffix: [String: [(key: String, name: String)]] = [:]

    private static let suffixLength = 7

    var count: Int { exact.count }

    mutating func add(number: String, name: String) {
        guard let key = PhoneKey.make(number), !name.isEmpty else { return }
        if exact[key] == nil { exact[key] = name }
        if key.count >= Self.suffixLength {
            bySuffix[String(key.suffix(Self.suffixLength)), default: []].append((key, name))
        }
    }

    func name(for number: String) -> String? {
        guard let key = PhoneKey.make(number) else { return nil }
        if let name = exact[key] { return name }
        guard key.count >= Self.suffixLength,
              let bucket = bySuffix[String(key.suffix(Self.suffixLength))] else { return nil }
        // 一方是另一方的后缀：通讯录里存的是本地号码、来电带国家码（或反过来）。
        return bucket.first { $0.key.hasSuffix(key) || key.hasSuffix($0.key) }?.name
    }

    /// 读全部联系人：一次遍历同时得到姓名索引和号码列表。耗时，不要在主线程调。
    static func loadFromContacts() -> (ContactIndex, [ContactNumber]) {
        var index = ContactIndex()
        var numbers: [ContactNumber] = []
        let store = CNContactStore()
        let keys: [any CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactPhoneNumbersKey as NSString,
            CNContactOrganizationNameKey as NSString,
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.sortOrder = .userDefault
        do {
            try store.enumerateContacts(with: request) { contact, _ in
                let fullName = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
                let name = fullName.isEmpty ? contact.organizationName : fullName
                guard !name.isEmpty else { return }
                for phone in contact.phoneNumbers {
                    let raw = phone.value.stringValue
                    index.add(number: raw, name: name)
                    let peer = PeerInput.normalize(raw)
                    guard !peer.isEmpty else { continue }
                    let label = phone.label.map { CNLabeledValue<CNPhoneNumber>.localizedString(forLabel: $0) }
                    numbers.append(ContactNumber(
                        id: contact.identifier + "|" + phone.identifier, name: name, label: label, peer: peer,
                        digits: raw.filter(\.isASCII).filter(\.isNumber)))
                }
            }
        } catch {
            AppLog.contacts.error("读取通讯录失败：\(String(describing: error), privacy: .public)")
        }
        return (index, numbers)
    }
}

/// 通讯录里的一个号码。
nonisolated struct ContactNumber: Identifiable, Sendable {
    let id: String
    let name: String
    /// 号码标签（"手机"、"住宅"……）。
    let label: String?
    let peer: PeerID
    let digits: String
}

/// 号码匹配用的键：只留数字，去掉模块所在地的国家码和长途冠字 0。
nonisolated enum PhoneKey {
    static func make(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPlus = trimmed.hasPrefix("+") || trimmed.hasPrefix("\u{FF0B}")
        var digits = String(trimmed.unicodeScalars.filter { ("0"..."9").contains($0) }.map(Character.init))
        guard !digits.isEmpty else { return nil }

        if digits.hasPrefix("0086") {
            digits.removeFirst(4)
        } else if digits.hasPrefix("86"), hasPlus || digits.count == 13 {
            // 带 + 的 86 是国家码；不带 + 但 13 位、86 开头的是漏了 + 的手机号。
            digits.removeFirst(2)
        } else if hasPlus {
            // 其他国家的号码保持原样，靠后缀匹配对上本地存法。
            return digits
        }
        // 固话的长途冠字：021 5888 1234 → 2158881234，与 +86 21 5888 1234 一致。
        if digits.hasPrefix("0"), !digits.hasPrefix("00"), digits.count >= 10 {
            digits.removeFirst()
        }
        return digits.isEmpty ? nil : digits
    }
}
