import Foundation
import Synchronization

/// 用户可见文案用哪种语言。简体中文是源语言，另有英文。
///
/// 包里每个 target 的文案在各自的 `Resources/Localizable.xcstrings` 里，key 是中文原文。
/// 取文案时显式按这里解析出的语言查（`string(_:bundle:)`），不交给 `Bundle` 自己挑：
/// 一是单元测试要能固定语言，不受跑测试那台机器的语言影响；二是系统语言都不支持时要回退英文，
/// 而 `Bundle` 的回退取决于各个 bundle 的开发语言，app、扩展、包的资源 bundle 不一定一致。
public enum AppLanguage: String, CaseIterable, Hashable, Sendable {
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    /// 系统语言一个都不支持时用的语言。
    public static let fallback = AppLanguage.english

    /// 查文案、格式化数字（复数规则）用的 locale。
    public var locale: Locale { Locale(identifier: rawValue) }

    /// 当前语言：固定过（`pin`）就用固定的，否则跟随系统（含系统设置里给 app 单独选的语言）。
    public static var current: AppLanguage {
        pinned.withLock { $0 } ?? system
    }

    /// 固定语言，传 nil 恢复跟随系统。给测试用：现有断言按中文原文写，测试里固定成简体中文。
    public static func pin(_ language: AppLanguage?) {
        pinned.withLock { $0 = language }
    }

    /// 按偏好顺序找第一个支持的语言，都不支持时用 `fallback`。
    ///
    /// 和系统挑 app 语言的口径一致：`zh-CN`、`zh-SG`、`zh-Hans-*` 以及其他写简体字的中文都算简体中文；
    /// 繁体（`zh-Hant`、`zh-TW`、`zh-HK`）不算，跳过它看下一个偏好。
    public static func resolve(preferredLanguages: [String]) -> AppLanguage {
        for identifier in preferredLanguages {
            if let language = match(identifier) { return language }
        }
        return fallback
    }

    /// 在指定 bundle 的 String Catalog 里按本语言查。查不到时得到 key 本身（中文原文）。
    public func string(_ key: String.LocalizationValue, bundle: Bundle) -> String {
        String(localized: LocalizedStringResource(key, locale: locale, bundle: .atURL(bundle.bundleURL)))
    }

    // MARK: - 内部

    private static let pinned = Mutex<AppLanguage?>(nil)

    /// 系统语言在进程里不会变（iOS 改系统语言、改 app 单独的语言都会重启 app），解析一次就够。
    private static let system = resolve(preferredLanguages: systemPreferredLanguages)

    private static var systemPreferredLanguages: [String] {
        #if DEBUG
        // 模拟宿主语言的注入点：`swift test` 没法给测试进程传 `-AppleLanguages`，用环境变量代替（逗号分隔）。
        if let raw = ProcessInfo.processInfo.environment["SIMLINK_PREFERRED_LANGUAGES"] {
            return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        #endif
        return Locale.preferredLanguages
    }

    private static func match(_ identifier: String) -> AppLanguage? {
        let language = Locale.Language(identifier: identifier)
        if language.languageCode == .english { return .english }
        // `zh`、`zh-CN` 这类不带书写系统的写法，补全后才知道是简体还是繁体。
        let script = language.script ?? Locale.Language(identifier: language.maximalIdentifier).script
        // 写简体字的只有中文（含粤语等），都用简体中文。
        if script == .hanSimplified { return .simplifiedChinese }
        return nil
    }
}

/// SimlinkCore 自己的文案（`Resources/Localizable.xcstrings`）。
func localized(_ key: String.LocalizationValue, in language: AppLanguage = .current) -> String {
    language.string(key, bundle: .module)
}
