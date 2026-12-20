import Foundation
import SimlinkCore
import os

/// app 层日志。不记短信正文和完整号码；号码用 `LogRedaction.number`。
nonisolated enum AppLog {
    static let subsystem = "Simlink"
    static let app = Logger(subsystem: subsystem, category: "app")
    static let session = Logger(subsystem: subsystem, category: "session")
    static let contacts = Logger(subsystem: subsystem, category: "contacts")
    static let debug = Logger(subsystem: subsystem, category: "debug")
    static let audio = Logger(subsystem: subsystem, category: "audio")
}

/// app 自己的文案（`Resources/Localizable.xcstrings`，key 是中文原文），按 `AppLanguage` 显式取，同包里的 `localized`。
nonisolated func localized(_ key: String.LocalizationValue, in language: AppLanguage = .current) -> String {
    language.string(key, bundle: .main)
}

/// 把各种错误翻成给人看的中文。
nonisolated enum ErrorText {
    static func describe(_ error: any Error) -> String {
        if let error = error as? GatewayError { return describe(error) }
        if error is CancellationError { return "已取消" }
        return "出错了，请稍后重试"
    }

    static func describe(_ error: GatewayError) -> String {
        switch error {
        case .unauthorized: "这台设备的授权已失效，需要重新配对"
        case .cursorExpired: "同步出错，请稍后重试"
        case .modemOffline: "家里的模块不在线"
        case .busy: "模块正在通话中"
        case .server(_, _, let message) where !message.isEmpty: message
        case .server(let status, _, _): "网关出错（\(status)）"
        case .transport: "连不上网关，请检查网络"
        case .decoding: "网关的响应无法识别，可能需要更新 app"
        }
    }

    /// 配对专用：配对码的错误要说得更具体。
    static func pairing(_ error: any Error) -> String {
        guard let error = error as? GatewayError else {
            if error is CredentialStoreError { return "无法把凭据存进钥匙串" }
            return describe(error)
        }
        switch error {
        case .server(_, let code, _) where code == "bad_code":
            return "配对码无效或已过期。请在网关上重新生成二维码。"
        case .server(let status, let code, _) where status == 429 || code == "rate_limited":
            return "尝试太频繁了，请稍等一会儿再试。"
        case .transport:
            return "连不上网关。请确认地址正确、网关已启动，并且手机能访问它。"
        default:
            return describe(error)
        }
    }

    static func pairingLink(_ error: PairingLink.ParseError) -> String {
        switch error {
        case .notALink: "这不是一个链接"
        case .wrongScheme: "这不是 Simlink 的配对链接"
        case .unsupportedAction: "这个 simlink 链接不是配对链接"
        case .missingBaseURL, .invalidBaseURL: "配对链接里的网关地址无效"
        case .missingCode: "配对链接里缺少配对码"
        }
    }
}

extension URL {
    /// 设置等处显示的网关地址：主机名，非默认端口时带上端口。
    nonisolated var displayHost: String {
        let host = host() ?? absoluteString
        guard let port else { return host }
        let defaultPort = scheme?.lowercased() == "https" ? 443 : 80
        return port == defaultPort ? host : "\(host):\(port)"
    }
}
