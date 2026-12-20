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

/// 无障碍朗读里把几段话连成一句：中文用全角逗号，英文用", "。
nonisolated func spokenList(_ parts: [String], in language: AppLanguage = .current) -> String {
    parts.joined(separator: localized("，", in: language))
}

/// 把各种错误翻成给人看的话。按 `AppLanguage` 取文案，测试可以指定语言。
nonisolated enum ErrorText {
    static func describe(_ error: any Error, in language: AppLanguage = .current) -> String {
        if let error = error as? GatewayError { return describe(error, in: language) }
        if error is CancellationError { return localized("已取消", in: language) }
        return localized("出错了，请稍后重试", in: language)
    }

    static func describe(_ error: GatewayError, in language: AppLanguage = .current) -> String {
        switch error {
        case .unauthorized: return localized("这台设备的授权已失效，需要重新配对", in: language)
        case .cursorExpired: return localized("同步出错，请稍后重试", in: language)
        case .modemOffline: return localized("家里的模块不在线", in: language)
        case .busy: return localized("模块正在通话中", in: language)
        case .server(let status, let code, let message):
            // 认识的错误码用 app 自己的说法（跟界面语言走）；不认识的才显示服务端的原文（docs/api.md 1.4）。
            if let known = GatewayError.message(forCode: code, in: language) { return known }
            return message.isEmpty ? localized("网关出错（\(status)）", in: language) : message
        case .transport: return localized("连不上网关，请检查网络", in: language)
        case .decoding: return localized("网关的响应无法识别，可能需要更新 app", in: language)
        }
    }

    /// 配对专用：配对码的错误要说得更具体。
    static func pairing(_ error: any Error, in language: AppLanguage = .current) -> String {
        guard let error = error as? GatewayError else {
            if error is CredentialStoreError { return localized("无法把凭据存进钥匙串", in: language) }
            return describe(error, in: language)
        }
        switch error {
        case .server(_, let code, _) where code == "bad_code":
            return localized("配对码无效或已过期。请在网关上重新生成二维码。", in: language)
        case .server(let status, let code, _) where status == 429 || code == "rate_limited":
            return localized("尝试太频繁了，请稍等一会儿再试。", in: language)
        case .transport:
            return localized("连不上网关。请确认地址正确、网关已启动，并且手机能访问它。", in: language)
        default:
            return describe(error, in: language)
        }
    }

    static func pairingLink(_ error: PairingLink.ParseError, in language: AppLanguage = .current) -> String {
        switch error {
        case .notALink: localized("这不是一个链接", in: language)
        case .wrongScheme: localized("这不是 Simlink 的配对链接", in: language)
        case .unsupportedAction: localized("这个 simlink 链接不是配对链接", in: language)
        case .missingBaseURL, .invalidBaseURL: localized("配对链接里的网关地址无效", in: language)
        case .missingCode: localized("配对链接里缺少配对码", in: language)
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
