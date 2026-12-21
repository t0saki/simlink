import Foundation

/// 对端号码的分类与显示格式化。纯函数，不查通讯录。
public struct Peer: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// 模块所在地编号计划里的手机号。
        case mobile
        /// 该编号计划里的固话或其他可拨打的长号码（400/800、带区号的座机）。
        case landline
        /// 非 +86 的国际号码（`+` 或 `00` 开头）。类型未知，按可拨打、可发短信处理。
        case international
        /// 服务短号：10086、95588、12306 这类。
        case shortCode
        /// 1069… / 1065… 这类短信通道号，不能回拨，回复通常也没用。
        case smsChannel
        /// 字母发件人，如 `Apple`。不能回复也不能拨打。
        case alphanumeric
        /// 号码被隐藏。
        case hidden
    }

    public let id: PeerID
    public let kind: Kind

    public init(_ id: PeerID) {
        self.id = id
        self.kind = Peer.classify(id)
    }

    /// 是不是一个真的号码（有数字可拨、可发）。字母发件人和隐藏号码不是。
    /// 这是唯一的硬性限制：分类是靠规则猜的，`isCallable` / `isTextable` 为 false 时
    /// 只应提示，用户坚持就照做，不替用户做决定。
    public var hasDialableNumber: Bool {
        switch kind {
        case .alphanumeric, .hidden: false
        case .mobile, .landline, .international, .shortCode, .smsChannel: true
        }
    }

    /// 按分类推测能不能打通电话。只是提示，不是限制，见 `hasDialableNumber`。
    public var isCallable: Bool {
        switch kind {
        case .mobile, .landline, .international, .shortCode: true
        case .smsChannel, .alphanumeric, .hidden: false
        }
    }

    /// 按分类推测能不能收到短信。通道号技术上可以发（退订用的 `T`、`TD`），所以也算。
    /// 只是提示，不是限制，见 `hasDialableNumber`。
    public var isTextable: Bool {
        switch kind {
        case .mobile, .international, .shortCode, .smsChannel: true
        case .landline, .alphanumeric, .hidden: false
        }
    }

    /// 去掉 `+86` / `0086` 后的本地号码数字；国际号码和非号码返回 nil。
    /// 长途冠字 `0` 保留（`02158881234` 原样）。
    public var nationalDigits: String? {
        let s = PeerInput.foldFullwidth(id).trimmingCharacters(in: .whitespaces)
        let digits = Peer.digits(of: s)
        guard !digits.isEmpty, kind != .alphanumeric, kind != .hidden, kind != .international else { return nil }
        if s.hasPrefix("+86") { return String(digits.dropFirst(2)) }
        if digits.hasPrefix("0086") { return String(digits.dropFirst(4)) }
        return digits
    }

    /// 界面上显示的号码：手机号 3-4-4，固话"区号 + 号码"分组，常见国际号码按国家码分组，其余原样。
    /// 分组是该编号计划里号码的书写习惯，不随界面语言变；只有隐藏号码的叫法跟语言走。
    public var displayNumber: String { displayNumber(in: .current) }

    public func displayNumber(in language: AppLanguage) -> String {
        switch kind {
        case .hidden:
            return localized("未知号码", in: language)
        case .alphanumeric, .shortCode, .smsChannel:
            return id
        case .mobile:
            // 带长途冠字的手机号（`013800138000`）也按 11 位分组。
            guard var n = nationalDigits else { return id }
            if n.count == 12, n.hasPrefix("0") { n.removeFirst() }
            guard n.count == 11 else { return id }
            return Peer.group(n, sizes: [3, 4, 4])
        case .international:
            let s = PeerInput.foldFullwidth(id).trimmingCharacters(in: .whitespaces)
            return Peer.formatInternational(s) ?? s
        case .landline:
            let s = PeerInput.foldFullwidth(id).trimmingCharacters(in: .whitespaces)
            guard var n = nationalDigits else { return id }
            // 带国家码的显示成模块所在地的拨号形式（补长途冠字 0）；不带的本来就有 0 或是 400/800。
            if n.hasPrefix("0") { n.removeFirst() }
            let hasTrunk = s.hasPrefix("+86") || Peer.digits(of: s).hasPrefix("0086") || Peer.digits(of: s).hasPrefix("0")
            return Peer.formatLandline(n, trunk: hasTrunk) ?? (hasTrunk ? "0" + n : id)
        }
    }

    /// 不带长途冠字的固话数字 → "021 5888 1234" / "0755 8888 1234" / "400 812 3123"。认不出的返回 nil。
    private static func formatLandline(_ n: String, trunk: Bool) -> String? {
        // 400/800 是全国统一号码，没有区号，带不带 +86 都不补 0。
        if n.count == 10, n.hasPrefix("400") || n.hasPrefix("800") {
            return group(n, sizes: [3, 3, 4])
        }
        guard trunk, let first = n.first else { return nil }
        // 010、02x 是两位区号，其余三位（加冠字 0 后是三位 / 四位）。
        let areaLength = first == "1" || first == "2" ? 2 : 3
        let local = n.count - areaLength
        guard local == 7 || local == 8 else { return nil }
        return group("0" + n, sizes: [areaLength + 1, local - 4, 4])
    }

    /// 只分组几个常见的国家码；其他国家原样显示，避免分错。
    private static func formatInternational(_ s: String) -> String? {
        guard s.hasPrefix("+") else { return nil }
        let d = digits(of: s)
        guard d.count == s.count - 1 else { return nil }
        if d.hasPrefix("65"), d.count == 10 { return "+65 " + group(String(d.dropFirst(2)), sizes: [4, 4]) }
        if d.hasPrefix("852") || d.hasPrefix("853"), d.count == 11 {
            return "+\(d.prefix(3)) " + group(String(d.dropFirst(3)), sizes: [4, 4])
        }
        if d.hasPrefix("1"), d.count == 11 { return "+1 " + group(String(d.dropFirst()), sizes: [3, 3, 4]) }
        return nil
    }

    private static func group(_ s: String, sizes: [Int]) -> String {
        var parts: [Substring] = []
        var rest = Substring(s)
        for size in sizes where !rest.isEmpty {
            parts.append(rest.prefix(size))
            rest = rest.dropFirst(size)
        }
        if !rest.isEmpty { parts.append(rest) }
        return parts.joined(separator: " ")
    }

    // MARK: - 分类

    static func digits(of s: String) -> String {
        String(s.unicodeScalars.filter { ("0"..."9").contains($0) })
    }

    static func classify(_ raw: String) -> Kind {
        let s = PeerInput.foldFullwidth(raw).trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return .hidden }
        // 服务端约定隐藏号码给空串，但 Asterisk 的 CallerID 可能原样漏过来这些词。
        if hiddenAliases.contains(s.lowercased()) { return .hidden }

        let allowed = CharacterSet(charactersIn: "+0123456789 -()")
        guard s.unicodeScalars.allSatisfy(allowed.contains) else { return .alphanumeric }

        let digits = digits(of: s)
        if digits.isEmpty { return .alphanumeric }

        if s.hasPrefix("+") {
            guard s.hasPrefix("+86") else { return .international }
            // 带 +86 的不可能是通道号：+86 10 6xxx xxxx 是北京固话，不是 106 通道。
            return classifyNational(droppingTrunkZero(digits.dropFirst(2)), allowSMSChannel: false)
        }
        if digits.hasPrefix("0086") {
            return classifyNational(droppingTrunkZero(digits.dropFirst(4)), allowSMSChannel: false)
        }
        // 国际冠字 00 + 其他国家码。只有 00 这种短串不算。
        if digits.hasPrefix("00"), digits.count > 4 { return .international }
        // 长途冠字 0（不含国际冠字 00）等同 +86：010 6234 5678 是北京固话，0138… 是手机。
        // 与服务端规范化（0 开头带区号 → +86 去掉 0）一致，保证规范化前后分类不变。
        if digits.hasPrefix("0"), !digits.hasPrefix("00") {
            return classifyNational(String(digits.dropFirst()), allowSMSChannel: false)
        }
        return classifyNational(digits, allowSMSChannel: true)
    }

    /// 国家码后面多写的长途冠字 `0`（`+86 (0)10 …`、`+86 0138…`）不算号码的一部分，与 `PeerInput` 一致。
    private static func droppingTrunkZero(_ n: Substring) -> String {
        n.count >= 2 && n.hasPrefix("0") && !n.hasPrefix("00") ? String(n.dropFirst()) : String(n)
    }

    static let hiddenAliases: Set<String> = [
        "anonymous", "unknown", "private", "restricted", "unavailable", "withheld",
    ]

    private static func classifyNational(_ n: String, allowSMSChannel: Bool) -> Kind {
        if n.count == 11, n.hasPrefix("1"), let second = n.dropFirst().first, ("3"..."9").contains(second) {
            return .mobile
        }
        if allowSMSChannel, n.hasPrefix("106"), n.count >= 8 { return .smsChannel }
        if n.count <= 6 { return .shortCode }
        if n.hasPrefix("95") || n.hasPrefix("96") || n.hasPrefix("400") || n.hasPrefix("800") {
            return n.count <= 8 && !n.hasPrefix("400") && !n.hasPrefix("800") ? .shortCode : .landline
        }
        return .landline
    }
}
