import Foundation

/// Lightweight localization helper backed by `Localizable.xcstrings` in `Bundle.main`.
///
/// Using English as the development language (`CFBundleDevelopmentRegion = en`)
/// ensures global macOS users get native English out of the box (and fallback),
/// while Chinese macOS users automatically get Simplified Chinese (`zh-Hans`).
enum MacL10n {
    nonisolated static var isChineseUI: Bool {
        guard let first = Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first else {
            return false
        }
        return first.lowercased().hasPrefix("zh")
    }

    nonisolated static var preferredLocale: Locale {
        if let first = Bundle.main.preferredLocalizations.first {
            return Locale(identifier: first)
        }
        return Locale.autoupdatingCurrent
    }

    /// Looks up a localized string by key from `Localizable.xcstrings`.
    nonisolated static func tr(_ key: String) -> String {
        NSLocalizedString(key, tableName: "Localizable", bundle: .main, value: key, comment: "")
    }

    /// Formats a localized string containing printf-style specifiers (`%@`, `%lld`, etc.).
    nonisolated static func tr(_ key: String, _ args: CVarArg...) -> String {
        let format = tr(key)
        return String(format: format, locale: preferredLocale, arguments: args)
    }
}
