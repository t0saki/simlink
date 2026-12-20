import Foundation

/// 配对链接 `simlink://pair?u=<base64url(网关根地址)>&c=<配对码>`，通常来自服务端生成的二维码。
public struct PairingLink: Hashable, Sendable {
    public static let scheme = "simlink"

    /// 网关根地址（http/https，可带路径前缀，去掉了末尾的 `/`）。
    public let baseURL: URL
    /// 一次性配对码。
    public let code: String

    public enum ParseError: Error, Hashable, Sendable {
        /// 根本不是链接（空串、无法解析成 URL）。
        case notALink
        /// scheme 不是 `simlink`（比如扫到了别的二维码）。
        case wrongScheme(String?)
        /// `simlink://` 后面不是 `pair`。
        case unsupportedAction(String?)
        case missingBaseURL
        /// `u` 不是合法的 base64url，或解出来不是 http/https 地址。
        case invalidBaseURL
        case missingCode
    }

    public init(baseURL: URL, code: String) {
        self.baseURL = baseURL
        self.code = code
    }

    /// 从扫码/粘贴得到的字符串解析。容忍首尾空白和换行。
    public init(string: String) throws(ParseError) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { throw .notALink }
        try self.init(url: url)
    }

    /// 从 URL 解析（如 `onOpenURL` 收到的链接）。
    public init(url: URL) throws(ParseError) {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw .notALink }
        guard let scheme = c.scheme?.lowercased(), scheme == Self.scheme else { throw .wrongScheme(c.scheme) }
        // `simlink://pair?...` 里 pair 是 host；也容忍 `simlink:pair?...` 这种把它当路径的写法。
        let action = (c.host?.isEmpty == false ? c.host : c.path)?.lowercased()
        guard action == "pair" else { throw .unsupportedAction(action) }

        let items = c.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value?.trimmingCharacters(in: .whitespaces)
        }
        guard let u = value("u"), !u.isEmpty else { throw .missingBaseURL }
        guard let base = Self.decodeBaseURL(u) else { throw .invalidBaseURL }
        guard let code = value("c"), !code.isEmpty else { throw .missingCode }
        self.init(baseURL: base, code: code)
    }

    /// 重新编码成链接，用于预览、测试和"复制配对链接"。
    public var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme
        c.host = "pair"
        c.queryItems = [
            URLQueryItem(name: "u", value: Self.base64url(baseURL.absoluteString)),
            URLQueryItem(name: "c", value: code),
        ]
        return c.url!
    }

    /// 明文 http 且指向公网地址：token、短信都会明文过公网，界面应醒目警告。
    /// http 指向 localhost / 回环 / 私网 / 链路本地 / `.local` 时视为开发环境，不算不安全。
    public var isInsecure: Bool {
        guard baseURL.scheme?.lowercased() == "http" else { return false }
        return !Self.isLocalHost(baseURL.host() ?? "")
    }

    // MARK: - 内部

    static func base64url(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 解 base64url（也接受标准 base64、有无填充都行），结果必须是带 host 的 http/https 地址。
    static func decodeBaseURL(_ encoded: String) -> URL? {
        var s = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s = s.replacingOccurrences(of: "=", with: "")
        let rem = s.count % 4
        if rem == 1 { return nil }
        if rem > 0 { s += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: s), var text = String(data: data, encoding: .utf8) else { return nil }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(), !host.isEmpty,
              url.query == nil, url.fragment == nil
        else { return nil }
        return url
    }

    static func isLocalHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return true }

        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4 {
            let octets = parts.compactMap { UInt8($0) }
            if octets.count == 4 {
                switch (octets[0], octets[1]) {
                case (127, _), (10, _), (192, 168), (169, 254): return true
                case (172, 16...31): return true
                default: return false
                }
            }
        }
        if host.contains(":") {
            // IPv6：回环、ULA（fc00::/7）、链路本地（fe80::/10）。
            if host == "::1" { return true }
            if host.hasPrefix("fc") || host.hasPrefix("fd") { return true }
            if host.hasPrefix("fe8") || host.hasPrefix("fe9") || host.hasPrefix("fea") || host.hasPrefix("feb") { return true }
        }
        return false
    }
}

/// 配对：用配对码向网关换设备凭据。
public enum Pairing {
    /// `POST /v1/pair`。成功后调用方应立刻把凭据存进 `CredentialStore`。
    /// 配对码无效或过期时抛 `GatewayError.server(status: 400, code: "bad_code", …)`。
    public static func pair(
        link: PairingLink, deviceName: String,
        session: URLSession = HTTPGatewayClient.defaultSession
    ) async throws -> Credentials {
        let http = HTTPTransport(
            baseURL: link.baseURL, token: nil, session: session, timeout: HTTPGatewayClient.defaultTimeout
        )
        let body = try HTTPTransport.body(WirePairRequest(code: link.code, deviceName: deviceName))
        let r: WirePairResponse = try await http.sendJSON("POST", ["v1", "pair"], body: body)
        Log.pairing.info("配对成功，设备 \(r.deviceID, privacy: .public)")
        return Credentials(baseURL: link.baseURL, deviceID: r.deviceID, token: r.token, pushKey: r.pushKey)
    }
}
