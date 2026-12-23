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
        // Arabic LETTERS only: Arabic-Indic digits/punctuation
        // in an otherwise English synopsis ("٢٠٢٤") used to
        // count as Arabic and win over real Arabic text.
        // Includes Arabic Extended-A (08A0…), which the old
        // ranges missed.
        text.unicodeScalars.contains { scalar in
            let value = scalar.value
            guard (0x0600...0x06FF).contains(value)
                    || (0x0750...0x077F).contains(value)
                    || (0x08A0...0x08FF).contains(value)
                    || (0xFB50...0xFDFF).contains(value)
                    || (0xFE70...0xFEFF).contains(value)
            else { return false }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter,
                 .titlecaseLetter, .modifierLetter, .otherLetter:
                return true
            default:
                return false
            }
        }
    }

    /// Pick the Arabic candidate when it really is Arabic, else
    /// fall back (never show an empty string over real text).
    static func preferredDescription(arabic: String?,
                                     fallback: String?) -> String? {
        if let arabic, containsArabic(arabic) { return arabic }
        if let fallback,
           !fallback.trimmingCharacters(
               in: .whitespacesAndNewlines).isEmpty {
            return fallback
        }
        return arabic
    }
}

extension AppStore {
    /// Translate using the active profile's language.
    func tr(_ arabic: String, _ english: String) -> String {
        L10n.tr(arabic, english, language: settings.language)
    }
}
