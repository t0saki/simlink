import Foundation

/// SimlinkStore 自己的文案（`Resources/Localizable.xcstrings`）。
func localized(_ key: String.LocalizationValue, in language: AppLanguage = .current) -> String {
    language.string(key, bundle: .module)
}
