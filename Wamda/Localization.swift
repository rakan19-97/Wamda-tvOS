import Foundation

/// Arabic-first localization. Strings live next to their call sites via
/// `store.tr("عربي", "English")` so the scaffold stays easy to audit;
/// a String Catalog can replace this later without changing call sites much.
enum L10n {
    static func tr(_ arabic: String, _ english: String, language: AppLanguage) -> String {
        language == .arabic ? arabic : english
    }

    /// True when the text contains Arabic-script characters.
    /// Used to prefer an Arabic synopsis per title (item 36):
    /// add-on descriptions are Arabic only when the add-on itself
    /// was configured for Arabic, so Wamda checks instead of
    /// assuming.
    static func containsArabic(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0x0600...0x06FF).contains($0.value)
                || (0x0750...0x077F).contains($0.value)
                || (0xFB50...0xFDFF).contains($0.value)
        }
    }

    /// Pick the Arabic candidate when it really is Arabic, else
    /// fall back (never show an empty string over real text).
    static func preferredDescription(arabic: String?,
                                     fallback: String?) -> String? {
        if let arabic, containsArabic(arabic) { return arabic }
        return fallback ?? arabic
    }
}

extension AppStore {
    /// Translate using the active profile's language.
    func tr(_ arabic: String, _ english: String) -> String {
        L10n.tr(arabic, english, language: settings.language)
    }
}
