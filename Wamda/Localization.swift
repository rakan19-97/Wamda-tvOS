import Foundation

/// Arabic-first localization. Strings live next to their call sites via
/// `store.tr("عربي", "English")` so the scaffold stays easy to audit;
/// a String Catalog can replace this later without changing call sites much.
enum L10n {
    static func tr(_ arabic: String, _ english: String, language: AppLanguage) -> String {
        language == .arabic ? arabic : english
    }
}

extension AppStore {
    /// Translate using the active profile's language.
    func tr(_ arabic: String, _ english: String) -> String {
        L10n.tr(arabic, english, language: settings.language)
    }
}
