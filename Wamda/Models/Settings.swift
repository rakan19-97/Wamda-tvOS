import SwiftUI

/// Tolerant field decoding (item 16): `decodeIfPresent` still THROWS
/// when a key exists but its value no longer matches the type — e.g.
/// an enum case renamed/removed between builds, or a field whose type
/// changed. One such field used to fail the whole profile array,
/// AppStore fell back to a fresh default profile, and the next
/// persist() overwrote the user's real data permanently. Every
/// persisted field now decodes through here: a bad field falls back
/// to its default, everything else survives.
extension KeyedDecodingContainer {
    func tolerant<T: Decodable>(_ type: T.Type, forKey key: K,
                                default fallback: T) -> T {
        tolerantOptional(type, forKey: key) ?? fallback
    }
    /// Also coerces the representation drift seen in add-on JSON
    /// and hand-edited/imported saves: numbers as strings
    /// ("2020", "8.7"), bools as "true"/1, strings as numbers,
    /// a lone string where a [String] belongs. Strict-typed
    /// decode failing used to drop the whole field (or, for
    /// lossy arrays, the whole element).
    func tolerantOptional<T: Decodable>(_ type: T.Type,
                                        forKey key: K) -> T? {
        if let value = (try? decodeIfPresent(type, forKey: key)) ?? nil {
            return value
        }
        // Coercions only; each is type-checked so unrelated
        // fields still fall back to their default.
        if type == Bool.self {
            if let text = (try? decodeIfPresent(
                    String.self, forKey: key)) ?? nil {
                switch text.trimmingCharacters(
                    in: .whitespaces).lowercased() {
                case "true", "yes", "1": return (true as Any) as? T
                case "false", "no", "0": return (false as Any) as? T
                default: return nil
                }
            }
            if let number = (try? decodeIfPresent(
                    Double.self, forKey: key)) ?? nil {
                return ((number != 0) as Any) as? T
            }
        } else if type == Int.self {
            if let number = (try? decodeIfPresent(
                    Double.self, forKey: key)) ?? nil,
               number.isFinite, abs(number) < 9.0e15 {
                return (Int(number.rounded()) as Any) as? T
            }
            if let text = (try? decodeIfPresent(
                    String.self, forKey: key)) ?? nil,
               let number = Double(text.trimmingCharacters(
                    in: .whitespaces)), number.isFinite, abs(number) < 9.0e15 {
                return (Int(number.rounded()) as Any) as? T
            }
        } else if type == Double.self {
            if let text = (try? decodeIfPresent(
                    String.self, forKey: key)) ?? nil,
               let number = Double(text.trimmingCharacters(
                    in: .whitespaces)
                    .replacingOccurrences(of: ",", with: ".")),
               number.isFinite {
                return (number as Any) as? T
            }
        } else if type == String.self {
            if let number = (try? decodeIfPresent(
                    Double.self, forKey: key)) ?? nil,
               number.isFinite {
                return ((number == number.rounded()
                    && abs(number) < 9.0e15
                    ? String(Int(number)) : String(number))
                    as Any) as? T
            }
            if let flag = (try? decodeIfPresent(
                    Bool.self, forKey: key)) ?? nil {
                return (String(flag) as Any) as? T
            }
        } else if type == [String].self {
            if let single = (try? decodeIfPresent(
                    String.self, forKey: key)) ?? nil,
               !single.isEmpty {
                return ([single] as Any) as? T
            }
        }
        return nil
    }
    /// Lossy array: one undecodable element is dropped, the rest load.
    func tolerantLossy<T: Decodable>(_ type: [T].Type, forKey key: K)
        -> [T] {
        (tolerantOptional(LossyArray<T>.self, forKey: key)?.elements) ?? []
    }
}

/// Array wrapper that drops undecodable elements instead of failing.
struct LossyArray<Element: Decodable>: Decodable {
    var elements: [Element]
    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var result: [Element] = []
        // Result cap: a runaway/hostile array (catalog, cast,
        // streams…) must not materialise unbounded models.
        // Elements past the cap are still consumed (the
        // container has to advance) but not retained; the
        // response byte caps bound the decode work itself.
        let cap = 5_000
        while !container.isAtEnd {
            // Failable wrapper always advances the container, even
            // when the element itself fails to decode.
            if let element = try container
                .decode(Failable<Element>.self).value,
               result.count < cap {
                result.append(element)
            }
        }
        elements = result
    }
    private struct Failable<T: Decodable>: Decodable {
        var value: T?
        init(from decoder: Decoder) throws {
            value = try? T(from: decoder)
        }
    }
}

// MARK: - Customization enums

enum AppLanguage: String, Codable, CaseIterable, Identifiable {
    case arabic, english
    var id: String { rawValue }
    var label: String { self == .arabic ? "العربية" : "English" }
    var layoutDirection: LayoutDirection { self == .arabic ? .rightToLeft : .leftToRight }
}

enum AppTheme: String, Codable, CaseIterable, Identifiable {
    case dark, oledBlack, glass, cinematic
    var id: String { rawValue }

    // Distinct character per theme (not just palette): background
    // treatment, card corner radius/material, accent behaviour and
    // focus motion. Other views consume these via ThemePalette.
    var labelArabic: String {
        switch self {
        case .dark: return "داكن"
        case .oledBlack: return "أسود OLED"
        case .glass: return "زجاجي"
        case .cinematic: return "سينمائي (مسائي)"
        }
    }
    var labelEnglish: String {
        switch self {
        case .dark: return "Dark"
        case .oledBlack: return "OLED Black"
        case .glass: return "Glass"
        case .cinematic: return "Cinematic (Evening)"
        }
    }
    var characterArabic: String {
        switch self {
        case .dark:
            return "خلفية كحلية هادئة وبطاقات مسطحة بحواف متوسطة وتركيز واضح بحلقة ملوّنة."
        case .oledBlack:
            return "أسود حقيقي يطفئ بكسلات OLED، بطاقات شبه مسطحة وحواف حادة وتركيز عالي التباين."
        case .glass:
            return "طبقات زجاجية شفافة فوق تدرّج ملوّن، حواف دائرية كبيرة وحركة تركيز ناعمة متمددة."
        case .cinematic:
            return "أجواء مسائية دافئة بتدرّج عنبري، حواف صغيرة وبطاقات دافئة وتركيز ذهبي متوهج."
        }
    }
    /// Card/poster corner radius character.
    var cardCornerRadius: CGFloat {
        switch self {
        case .dark: return 18
        case .oledBlack: return 10
        case .glass: return 28
        case .cinematic: return 14
        }
    }
    /// Focus zoom character (glass breathes most, OLED barely moves).
    var focusScale: CGFloat {
        switch self {
        case .dark: return 1.04
        case .oledBlack: return 1.02
        case .glass: return 1.07
        case .cinematic: return 1.05
        }
    }
    var focusAnimationDuration: Double {
        switch self {
        case .dark: return 0.18
        case .oledBlack: return 0.12
        case .glass: return 0.32
        case .cinematic: return 0.24
        }
    }
    /// Focus ring width. Cinematic/evening is deliberately thick and
    /// fully opaque — the old thin translucent ring read as a
    /// "ghost cursor" on the warm dark background.
    var focusBorderWidth: CGFloat {
        switch self {
        case .dark: return 4
        case .oledBlack: return 4
        case .glass: return 3
        case .cinematic: return 5
        }
    }
    var focusGlowOpacity: Double {
        switch self {
        case .dark: return 0.55
        case .oledBlack: return 0.75
        case .glass: return 0.45
        case .cinematic: return 0.90
        }
    }
    /// How strongly the accent tints surfaces (glass/cinematic wash
    /// surfaces with the accent; dark/OLED keep accent to the cursor).
    var accentSurfaceWashOpacity: Double {
        switch self {
        case .dark: return 0.0
        case .oledBlack: return 0.0
        case .glass: return 0.10
        case .cinematic: return 0.07
        }
    }
}

enum NavigationStyle: String, Codable, CaseIterable, Identifiable {
    case sidebar, topBar, none
    var id: String { rawValue }
}

enum PosterShape: String, Codable, CaseIterable, Identifiable {
    case portrait, landscape
    var id: String { rawValue }
    var aspectRatio: CGFloat { self == .portrait ? 2.0 / 3.0 : 16.0 / 9.0 }
}

enum PosterSize: String, Codable, CaseIterable, Identifiable {
    case compact, standard, large
    var id: String { rawValue }
    var width: CGFloat {
        switch self {
        case .compact: return 180
        case .standard: return 240
        case .large: return 320
        }
    }
}

/// Real fonts shipped with tvOS (Arabic-capable first). The old
/// system/rounded/serif design options are gone; saved values
/// migrate: system -> Geeza Pro, rounded -> Avenir Next,
/// serif -> Damascus. If a named font is ever missing on a tvOS
/// build, Font.custom falls back to the system font automatically.
enum FontChoice: String, Codable, CaseIterable, Identifiable {
    case geezaPro, alNile, damascus
    case helveticaNeue, avenirNext, futura
    var id: String { rawValue }

    /// PostScript name as installed on tvOS.
    var fontName: String {
        switch self {
        case .geezaPro: return "GeezaPro"
        case .alNile: return "AlNile"
        case .damascus: return "Damascus"
        case .helveticaNeue: return "HelveticaNeue"
        case .avenirNext: return "AvenirNext-Regular"
        case .futura: return "Futura-Medium"
        }
    }
    var label: String {
        switch self {
        case .geezaPro: return "Geeza Pro"
        case .alNile: return "Al Nile"
        case .damascus: return "Damascus"
        case .helveticaNeue: return "Helvetica Neue"
        case .avenirNext: return "Avenir Next"
        case .futura: return "Futura"
        }
    }
    var supportsArabic: Bool {
        switch self {
        case .geezaPro, .alNile, .damascus: return true
        case .helveticaNeue, .avenirNext, .futura: return false
        }
    }
    /// Kept for existing call sites that build `.system(size:design:)`;
    /// new code should use `font(size:weight:)` so the named font
    /// actually applies.
    var design: Font.Design { .default }

    func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        Font.custom(fontName, size: size).weight(weight)
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "system": self = .geezaPro
        case "rounded": self = .avenirNext
        case "serif": self = .damascus
        default: self = FontChoice(rawValue: raw) ?? .geezaPro
        }
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum TextSizeChoice: String, Codable, CaseIterable, Identifiable {
    case small, standard, large
    var id: String { rawValue }
    var scale: CGFloat {
        switch self {
        case .small: return 0.9
        case .standard: return 1.0
        case .large: return 1.15
        }
    }
}

enum DetailLayout: String, Codable, CaseIterable, Identifiable {
    case backdropFirst, posterFirst
    var id: String { rawValue }
}

enum SubtitlePosition: String, Codable, CaseIterable, Identifiable {
    case bottom, lowerThird, center
    var id: String { rawValue }
}

enum PlayerPreference: String, Codable, CaseIterable, Identifiable {
    case auto, native, wideCompat, externalInfuse
    var id: String { rawValue }
}

enum QualityPreference: String, Codable, CaseIterable, Identifiable {
    case auto, uhd4k, fullHD, hd
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto"
        case .uhd4k: return "4K"
        case .fullHD: return "1080p"
        case .hd: return "720p"
        }
    }
}

/// Forward-buffer depth for the remux (AetherEngine) engine. Heavy UHD
/// remuxes run 55–90 Mbps with spikes above 110 Mbps, so the default is
/// deeper than a typical streaming app. Values map to AetherEngine
/// `LoadOptions.forwardBufferSegments` (≈4 s segments) and a session-cache
/// byte budget; the engine still bounds the cache by free disk space.
enum BufferSizeChoice: String, Codable, CaseIterable, Identifiable {
    case standard, large, maximum
    var id: String { rawValue }
    var forwardBufferSegments: Int {
        switch self {
        case .standard: return 10    // ≈40 s (engine default)
        case .large: return 30       // ≈120 s
        case .maximum: return 75     // ≈300 s
        }
    }
    var sessionCacheByteBudget: Int64 {
        switch self {
        case .standard: return 512 * 1024 * 1024
        case .large: return 1536 * 1024 * 1024
        case .maximum: return 4 * 1024 * 1024 * 1024
        }
    }
}

/// How remux audio reaches the output. Rakan's setup is an LG C2 OLED
/// with the TV's built-in speakers (no receiver/soundbar), and the C2
/// does not decode DTS — so the engine must decode TrueHD/DTS/DTS-HD
/// internally and downmix cleanly. Height-channel rendering is therefore
/// NOT enabled (no TrueHDObjectAudio/DTSXObjectAudio traits); the
/// surround/lossless cases stay available for a future soundbar.
enum AudioOutputPreference: String, Codable, CaseIterable, Identifiable {
    /// Stereo downmix for TV speakers with dialogue lift (default).
    case tvSpeakers
    /// TV speakers + night-mode compression (quiet explosions, clear voices).
    case tvSpeakersNight
    /// Multichannel bridge (E-AC-3/FLAC) for a soundbar/receiver.
    case surround
    /// Lossless multichannel PCM bridge, no height rendering.
    case losslessPCM
    var id: String { rawValue }
}

/// Preferred audio codec when a remux carries several tracks in the
/// preferred language. Applied after load by selecting the matching track.
enum AudioCodecPreference: String, Codable, CaseIterable, Identifiable {
    case auto, trueHD, dts, eac3
    var id: String { rawValue }
}

/// Preferred subtitle format class when several tracks match the language.
/// PGS is the bitmap format on UHD Blu-ray remuxes; ASS is common for anime.
enum SubtitleFormatPreference: String, Codable, CaseIterable, Identifiable {
    case auto, text, pgs, ass
    var id: String { rawValue }
}

enum AccountProvider: String, Codable, CaseIterable, Identifiable {
    case stremio, nuvio
    var id: String { rawValue }
    var label: String { self == .stremio ? "Stremio" : "Nuvio" }
}

/// Debrid service used to turn torrent (infoHash) streams into direct
/// HTTPS links with the user's own API key (Keychain only).
enum DebridProvider: String, Codable, CaseIterable, Identifiable {
    case none, realDebrid, torBox
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "—"
        case .realDebrid: return "Real-Debrid"
        case .torBox: return "TorBox"
        }
    }
}

/// Personal verdict replacing the old 1...5 star rating UI:
/// like / dislike only. Trakt mapping is like = 10, dislike = 2,
/// which equals 5 / 1 stars on the existing stars x 2 Trakt sync,
/// so TraktService/AppStore rating plumbing keeps working.
enum PersonalVerdict: String, Codable, CaseIterable, Identifiable {
    case like, dislike
    var id: String { rawValue }
    var traktRating: Int { self == .like ? 10 : 2 }
    /// Equivalent on the legacy 1...5 star scale (stars x 2 = Trakt).
    var starsEquivalent: Int { self == .like ? 5 : 1 }
    /// Migrate a legacy star rating: 4-5 like, 1-2 dislike, 3 neutral.
    init?(stars: Int) {
        if stars >= 4 { self = .like }
        else if stars <= 2 { self = .dislike }
        else { return nil }
    }
}

/// How the detail page orders streams from the user's add-ons.
/// Poster/backdrop artwork quality. 4K requests the original/largest
/// variant the source CDN offers; actual resolution depends on what
/// the add-on provides (see ArtworkURL).
/// Preferred HDR flavour for smart auto-select scoring.
enum AutoHDRPreference: String, Codable, CaseIterable, Identifiable {
    case any, dolbyVision, hdr10, hdr10Plus, sdr
    var id: String { rawValue }
}

/// How a skip segment (intro / recap / outro) is offered:
/// يدوي = in-player button, تلقائي = applied automatically when a
/// chapter marker or learned timing identifies the segment.
enum SkipSegmentMode: String, Codable, CaseIterable, Identifiable {
    case manual, automatic
    var id: String { rawValue }
}

enum ClockPosition: String, Codable, CaseIterable, Identifiable {
    case right, left
    var id: String { rawValue }
}

/// Muted trailer preview delay: how long focus must rest on a
/// poster / hero / trailer tile before the preview starts.
/// Direct-URL trailers only (YouTube-only never previews).
/// Raw value is the delay in seconds; 0 = off.
enum TrailerPreviewDelay: Int, Codable, CaseIterable, Identifiable {
    case off = 0
    case oneSecond = 1
    case threeSeconds = 3
    case fiveSeconds = 5
    var id: Int { rawValue }
    /// Nil when off, else the focus-rest delay.
    var seconds: TimeInterval? {
        self == .off ? nil : TimeInterval(rawValue)
    }
    var labelArabic: String {
        switch self {
        case .off: return "إيقاف"
        case .oneSecond: return "بعد ثانية"
        case .threeSeconds: return "بعد ٣ ثوانٍ"
        case .fiveSeconds: return "بعد ٥ ثوانٍ"
        }
    }
    var labelEnglish: String {
        switch self {
        case .off: return "Off"
        case .oneSecond: return "After 1 second"
        case .threeSeconds: return "After 3 seconds"
        case .fiveSeconds: return "After 5 seconds"
        }
    }

    /// Tolerant: an unknown saved value falls back to the default
    /// instead of failing the whole settings decode.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(Int.self)
        self = TrailerPreviewDelay(rawValue: raw) ?? .threeSeconds
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum PosterQuality: String, Codable, CaseIterable, Identifiable {
    case normal, high, uhd4k
    var id: String { rawValue }
}

enum StreamSortOrder: String, Codable, CaseIterable, Identifiable {
    /// Score every stream against the ranking preferences.
    /// Explicit choice only — no longer the default.
    case smart
    case quality
    case size
    /// Keep add-on grouping/order exactly as returned (default):
    /// the add-on's own filter/sort configuration decides.
    case addonOrder
    var id: String { rawValue }
}

/// Highest age certification a kids profile may see. Certification is
/// only known when an add-on's meta carries it; unknown stays visible
/// (most add-on metas omit it — hiding unknowns would empty the app).
enum KidsMaxCertification: String, Codable, CaseIterable, Identifiable {
    case g, pg, pg13, r
    var id: String { rawValue }
    /// Ordinal compared against `CertificationRank.rank(of:)`.
    var rank: Int {
        switch self {
        case .g: return 0
        case .pg: return 2
        case .pg13: return 3
        case .r: return 4
        }
    }
}

/// Maps certification strings from add-on meta to an ordinal rank.
enum CertificationRank {
    static func rank(of certification: String?) -> Int? {
        guard let raw = certification?
            .trimmingCharacters(in: .whitespaces).uppercased(),
              !raw.isEmpty else { return nil }
        switch raw {
        case "G", "TV-G", "TV-Y", "U", "0", "TP": return 0
        case "TV-Y7", "TV-Y7-FV", "7", "PG-7": return 1
        case "PG", "TV-PG", "12", "12A": return 2
        case "PG-13", "TV-14", "13", "15", "16": return 3
        case "R", "TV-MA", "18", "NC-17", "X": return 4
        default: return nil
        }
    }
}

// MARK: - Home rows & collections

/// One configurable row on the home screen. Catalog rows point at an
/// installed add-on catalog; built-in rows are identified by `kind`.
struct HomeRowConfig: Codable, Identifiable, Hashable {
    enum Kind: String, Codable {
        case continueWatching, library, catalog, collection
        case smartTopRated, smartUnwatched, smartNewThisWeek
    }

    var id: String
    var kind: Kind
    var title: String
    var isHidden: Bool = false
    // Catalog rows only:
    var addonManifestURL: String? = nil
    var catalogType: String? = nil
    var catalogID: String? = nil
    // Collection rows only:
    var collectionID: String? = nil

    static func builtIns() -> [HomeRowConfig] {
        [
            HomeRowConfig(id: "row.continue", kind: .continueWatching, title: "أكمل المشاهدة"),
            HomeRowConfig(id: "row.library", kind: .library, title: "قائمتي"),
            HomeRowConfig(id: "row.smart.topRated", kind: .smartTopRated, title: "أعلى تقييم في قائمتي"),
            HomeRowConfig(id: "row.smart.unwatched", kind: .smartUnwatched, title: "لم أشاهده بعد"),
            HomeRowConfig(id: "row.smart.newWeek", kind: .smartNewThisWeek, title: "جديد هذا الأسبوع")
        ]
    }
}

/// A user-made collection, e.g. "أفلام نهاية الأسبوع".
/// Items are stored as meta IDs ("tt…" etc.) plus the type needed to reopen them.
struct MediaCollection: Codable, Identifiable, Hashable {
    struct Item: Codable, Hashable {
        var metaID: String
        var type: String
        var name: String
        var poster: String?
        /// Epoch seconds added (قائمتي sort); nil for legacy items.
        var addedAt: Double?
        var year: Int?
        var rating: Double?
        /// Extra metadata for smart lists / tonight picker.
        var background: String? = nil
        var overview: String? = nil
        var genres: [String]? = nil
        var runtimeMinutes: Int? = nil
    }

    var id: String = UUID().uuidString
    var name: String
    var items: [Item] = []
}

// MARK: - The full customization settings model

struct CustomizationSettings: Codable, Hashable {
    /// Persisted schema version. Bump when a migration is added;
    /// the decoder migrates older saves forward and never rejects
    /// them (item 16).
    var settingsSchemaVersion: Int = 2
    /// One-time clean-poster migration: saves from before this flag
    /// existed get poster badges + title-under-poster switched off
    /// exactly once; after that the user's own toggles stick.
    var cleanPosterMigrationApplied: Bool = true
    /// One-time migration to the approved top-bar navigation
    /// (2026-12-22): existing installs switch once; afterwards
    /// the user's own choice in Appearance sticks.
    var topBarMigrationApplied: Bool = true
    /// One-time stream-order migration: `.smart` used to be the
    /// saved default, so a pre-flag save holding `.smart` is
    /// indistinguishable from an untouched setting. Such saves
    /// switch once to `.addonOrder` (respect the add-on's own
    /// filter order); a deliberately chosen quality/size order
    /// is kept, and re-picking `.smart` afterwards sticks
    /// because the flag is then present.
    var streamOrderMigrationApplied: Bool = true
    /// One-time spoiler-default migration: hideSpoilers used to
    /// default ON, so a pre-flag save holding `true` is
    /// indistinguishable from an untouched setting. Such saves
    /// switch OFF once (protection is opt-in only); enabling it
    /// afterwards sticks because the flag is then present.
    var hideSpoilersMigrationApplied: Bool = true
    // Language & appearance
    var language: AppLanguage = .arabic
    var theme: AppTheme = .dark
    /// Optional (nil = Wamda amber default) so presets/imports
    /// that carry no accent decode cleanly; see `accentHexOrDefault`.
    var accentHex: String? = "#FFB43C"         // Wamda amber
    /// Non-optional accent for rendering/labels.
    var accentHexOrDefault: String { accentHex ?? "#FFB43C" }
    var backgroundHex: String? = nil           // nil = theme default
    var navigationStyle: NavigationStyle = .topBar
    var posterShape: PosterShape = .portrait
    var posterSize: PosterSize = .standard
    var posterQuality: PosterQuality = .high
    /// Detail page artwork (backdrop/poster/episode stills) always
    /// requests the maximum variant the source offers (TMDB
    /// original), decoded at display size — independent of the
    /// row poster quality above. Default on.
    var detailArtworkMaxQuality: Bool = true
    var fontChoice: FontChoice = .geezaPro
    var textSize: TextSizeChoice = .standard
    /// Numeric text size 30...200 (%). `textScale` is the value new
    /// code should multiply font sizes by; legacy `textSize` is kept
    /// in sync (nearest step) for views not yet migrated.
    var textSizePercent: Int = 100
    /// Extra-black OLED background on top of any theme.
    var oledExtraBlack: Bool = false
    /// 0.5 / 0.75 / 1.0 — 1.0 is true black (pixels off).
    var oledBlackIntensity: Double = 1.0
    /// Show the title under posters (default off, clean posters).
    var showPosterTitle: Bool = false
    /// Subtitle font (same tvOS font list as the UI font).
    var subtitleFontChoice: FontChoice = .geezaPro
    /// Debrid provider for infoHash streams (key in Keychain only).
    var debridProvider: DebridProvider = .none
    /// Automatically resolve infoHash streams via debrid on play.
    var debridAutoResolve: Bool = true

    var textScale: CGFloat {
        CGFloat(min(max(textSizePercent, 30), 200)) / 100.0
    }
    /// The one helper views should use for text: the chosen named
    /// font at `size` points scaled by the 30-200% text size.
    /// `Text(...).font(settings.scaledFont(size: 30, weight: .bold))`
    func scaledFont(size: CGFloat,
                    weight: Font.Weight = .regular) -> Font {
        fontChoice.font(size: size * textScale, weight: weight)
    }
    /// Scaled point size for layout that must grow with the text
    /// (row heights, icon frames) without changing the font.
    func scaledSize(_ size: CGFloat) -> CGFloat { size * textScale }
    /// Subtitle font at a scaled size (subtitle font choice x
    /// numeric subtitle size x text size).
    func scaledSubtitleFont(size: CGFloat,
                            weight: Font.Weight = .semibold) -> Font {
        subtitleFontChoice.font(
            size: size * textScale * subtitleScale, weight: weight)
    }
    /// Nearest legacy step for a percent value.
    static func nearestTextSize(percent: Int) -> TextSizeChoice {
        if percent < 95 { return .small }
        if percent > 108 { return .large }
        return .standard
    }

    // Poster badges — clean by default: no overlays on posters.
    // (Rating badge removed entirely; field kept for import compat.)
    var showRatingBadge: Bool = false
    var showYearBadge: Bool = false
    var showQualityBadge: Bool = false
    var showDurationBadge: Bool = false

    // Home
    var showHeroBanner: Bool = true
    var homeRows: [HomeRowConfig] = HomeRowConfig.builtIns()

    // Detail page
    var detailLayout: DetailLayout = .backdropFirst
    /// Episode spoiler protection. Default OFF always: only
    /// the user's own toggle in Settings turns it on.
    var hideSpoilers: Bool = false

    // Subtitles
    /// Legacy 3-step subtitle size, kept in sync (nearest step)
    /// for the player build that still reads `subtitleSize.scale`.
    var subtitleSize: TextSizeChoice = .standard
    /// Numeric subtitle size 30...200 (%) — the value Settings
    /// edits with the remote arrows (item 15), replacing the old
    /// 3-option picker. `subtitleScale` is what renderers should
    /// multiply by; older saves migrate from `subtitleSize`
    /// (small 90 / standard 100 / large 115) in the decoder.
    var subtitleSizePercent: Int = 100
    var subtitleScale: CGFloat {
        CGFloat(min(max(subtitleSizePercent, 30), 200)) / 100.0
    }
    var subtitleColorHex: String = "#FFFFFF"
    var subtitleBackground: Bool = true
    var subtitlePosition: SubtitlePosition = .bottom

    // Playback
    var playerPreference: PlayerPreference = .auto
    var showSkipIntro: Bool = true
    var showNextEpisode: Bool = true
    var preferredQuality: QualityPreference = .auto
    /// جودة المحتوى: global detail stream filter (0=all,1=SD..4=4K).
    var contentQualityRank: Int = 0
    var contentHDRFilter: String = ""
    var contentRemuxOnly: Bool = false
    var preferredAudioLanguage: String = "ar"
    var preferredSubtitleLanguage: String = "ar"

    // Remux playback (4K UHD remux / Dolby Vision / HDR priority)
    var bufferSize: BufferSizeChoice = .large
    var audioOutput: AudioOutputPreference = .tvSpeakers
    var preferredAudioCodec: AudioCodecPreference = .auto
    var subtitleFormat: SubtitleFormatPreference = .auto
    /// Mirror of tvOS Match Content (frame rate + dynamic range). When on,
    /// the remux engine drives the TV's mode switch itself. The user must
    /// also enable Settings → Video and Audio → Match Content on Apple TV.
    var matchContentEnabled: Bool = true
    /// Host assertion that the TV presents Dolby Vision. Only adds a
    /// capability; leave off unless the TV is known to support DV and
    /// playback falls back to HDR10 without it.
    var panelPresentsDolbyVision: Bool = true   // LG C2 presents Dolby Vision
    /// Route Dolby Vision Profile 7 (dual-layer FEL) streams to
    /// Infuse automatically instead of the internal player.
    /// Default OFF: internal playback stays the behaviour until
    /// the user explicitly enables the Infuse handoff.
    var routeProfile7ToInfuse: Bool = false
    /// Dialogue lift (center-channel gain) for TV-speaker downmix.
    var dialogueBoost: Bool = true
    /// Loudness normalization target for quiet remux mixes.
    var loudnessNormalization: Bool = false

    // Accounts & sync
    var activeProvider: AccountProvider = .stremio
    var traktSyncEnabled: Bool = false
    /// Scrobble internal playback (start/pause/stop) to Trakt.
    var traktScrobbleEnabled: Bool = true
    /// Pull playback progress + watched history from Trakt (this is what
    /// brings Infuse progress back into Wamda).
    var traktPullEnabled: Bool = true
    /// Push "mark watched" actions from Wamda to Trakt history.
    var traktPushWatchedEnabled: Bool = true
    var tmdbSyncEnabled: Bool = false
    /// Sync the أبغى أشوفه watchlist with Trakt (both ways, automatic).
    var traktWatchlistEnabled: Bool = true

    // Stream ranking (smart auto-select). Display order
    // defaults to the add-ons' own order; smart reshuffling
    // only when the user explicitly picks it.
    var streamSortOrder: StreamSortOrder = .addonOrder
    var preferRemuxStreams: Bool = true
    var preferDolbyVision: Bool = true
    /// 0 = unlimited. Streams larger than this are heavily deprioritised.
    var maxStreamSizeGB: Double = 0

    // Player extras
    /// Global default subtitle offset in ms (+ = subtitles later).
    /// Per-title values stored on the profile override this.
    var subtitleOffsetMs: Int = 0
    /// Global default audio offset in ms (+ = audio later; remux engine).
    var audioOffsetMs: Int = 0
    var showPlaybackStats: Bool = false
    var defaultPlaybackSpeed: Double = 1.0

    // Calendar & notifications
    /// Local notifications for new episodes of followed shows.
    /// Permission is requested only when this is switched on.
    var episodeNotificationsEnabled: Bool = false

    // Kids mode (applies when the active profile is a kids profile)
    var kidsMaxCertification: KidsMaxCertification = .pg

    // Detail-page rating sources (row above the synopsis)
    var showIMDbRating: Bool = true
    var showTraktRating: Bool = true
    var showTMDBRating: Bool = true
    var showRottenTomatoesRating: Bool = true
    var showMetacriticRating: Bool = true
    /// تشغيل الإعلان تلقائيًا عند التركيز على بلاطة الكاميرا.
    /// Legacy master switch; `trailerPreviewDelay` supersedes it
    /// (kept so older saves/exports migrate — see decoder).
    var trailerAutoplayOnFocus: Bool = true
    /// Focus-rest delay before the muted trailer preview starts
    /// (poster rows, hero/banner, detail trailer tile).
    /// Default 3 s; .off disables every preview.
    var trailerPreviewDelay: TrailerPreviewDelay = .threeSeconds
    /// Optional on-screen clock (top corner overlay).
    var showClock: Bool = true
    var clockPosition: ClockPosition = .right
    /// Launch splash: Wamda letters appear sequentially with a
    /// glass shimmer (skippable with any remote press).
    var splashEnabled: Bool = true
    /// Play the approved splash sound (door creak + cinematic hit).
    var splashSoundEnabled: Bool = true

    // Discovery extras (cast/similar/ratings/subtitle indicator are
    // always available on the detail page; these gate the ambient ones)
    /// Muted trailer preview in the hero when a Home poster holds focus.
    var posterFocusPreviewEnabled: Bool = true
    /// Smart-list home rows (أعلى تقييم / لم أشاهده بعد / جديد هذا الأسبوع).
    var showSmartTopRatedRow: Bool = true
    var showSmartUnwatchedRow: Bool = true
    var showSmartNewThisWeekRow: Bool = true
    /// Screensaver idle minutes: 0 = off, else 2/5/10.
    var screensaverMinutes: Int = 0
    /// Auto theme by time of day (day/evening picks + start hours).
    var autoThemeEnabled: Bool = false
    var dayTheme: AppTheme = .glass
    var eveningTheme: AppTheme = .cinematic
    var dayThemeStartHour: Int = 7
    var eveningThemeStartHour: Int = 19

    // Cinema mode + smart skip + auto-play quality filters
    /// وضع السينما: deep buffer, stats/clock off during playback,
    /// dimmed chrome; session overrides only, restored after.
    var cinemaModeEnabled: Bool = false
    /// Learn intro end per show from skip/seek actions.
    var smartSkipEnabled: Bool = true
    /// Legacy master auto-apply flag; superseded by the per-segment
    /// modes below (kept so older exports migrate: when true and no
    /// per-segment mode was saved, all three default to تلقائي).
    var smartSkipAutoApply: Bool = false
    // Explicit per-segment skip options: المقدمة / الملخص / النهاية.
    var skipIntroEnabled: Bool = true
    var skipIntroMode: SkipSegmentMode = .manual
    var skipRecapEnabled: Bool = true
    var skipRecapMode: SkipSegmentMode = .manual
    var skipOutroEnabled: Bool = true
    var skipOutroMode: SkipSegmentMode = .manual
    /// Auto-select quality window (ranks: 1 SD … 4 = 4K; 0 = no min).
    var autoMinQualityRank: Int = 0
    var autoMaxQualityRank: Int = 4
    var autoOnly4KRemux: Bool = false
    var autoExcludeLowQuality: Bool = true
    var autoPreferredHDR: AutoHDRPreference = .any
    // (max file size reuses maxStreamSizeGB as a hard auto filter
    // when > 0; manual list always remains available.)

    /// Theme actually applied right now (auto schedule when enabled).
    func effectiveTheme(at date: Date = Date()) -> AppTheme {
        guard autoThemeEnabled else { return theme }
        let hour = Calendar.current.component(.hour, from: date)
        let day = min(max(dayThemeStartHour, 0), 23)
        let evening = min(max(eveningThemeStartHour, 0), 23)
        if day == evening { return dayTheme }
        if day < evening {
            return (hour >= day && hour < evening) ? dayTheme : eveningTheme
        }
        return (hour >= day || hour < evening) ? dayTheme : eveningTheme
    }

    init() {}

    /// Tolerant decoding so settings exported by older/newer builds still import.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CustomizationSettings()
        language = c.tolerant(AppLanguage.self, forKey: .language, default: d.language)
        theme = c.tolerant(AppTheme.self, forKey: .theme, default: d.theme)
        accentHex = c.tolerantOptional(String.self, forKey: .accentHex) ?? d.accentHex
        backgroundHex = c.tolerantOptional(String.self, forKey: .backgroundHex)
        navigationStyle = c.tolerant(NavigationStyle.self, forKey: .navigationStyle, default: d.navigationStyle)
        posterShape = c.tolerant(PosterShape.self, forKey: .posterShape, default: d.posterShape)
        posterSize = c.tolerant(PosterSize.self, forKey: .posterSize, default: d.posterSize)
        posterQuality = c.tolerant(PosterQuality.self, forKey: .posterQuality, default: d.posterQuality)
        detailArtworkMaxQuality = c.tolerant(Bool.self, forKey: .detailArtworkMaxQuality, default: d.detailArtworkMaxQuality)
        fontChoice = c.tolerant(FontChoice.self, forKey: .fontChoice, default: d.fontChoice)
        textSize = c.tolerant(TextSizeChoice.self, forKey: .textSize, default: d.textSize)
        // Percent migrates from the legacy 3-step size when absent.
        textSizePercent = min(max(
            c.tolerant(Int.self, forKey: .textSizePercent,
                       default: Int((textSize.scale * 100).rounded())),
            30), 200)
        oledExtraBlack = c.tolerant(Bool.self, forKey: .oledExtraBlack, default: d.oledExtraBlack)
        oledBlackIntensity = c.tolerant(Double.self, forKey: .oledBlackIntensity, default: d.oledBlackIntensity)
        showPosterTitle = c.tolerant(Bool.self, forKey: .showPosterTitle, default: d.showPosterTitle)
        subtitleFontChoice = c.tolerant(FontChoice.self, forKey: .subtitleFontChoice, default: d.subtitleFontChoice)
        debridProvider = c.tolerant(DebridProvider.self, forKey: .debridProvider, default: d.debridProvider)
        debridAutoResolve = c.tolerant(Bool.self, forKey: .debridAutoResolve, default: d.debridAutoResolve)
        showRatingBadge = c.tolerant(Bool.self, forKey: .showRatingBadge, default: d.showRatingBadge)
        showYearBadge = c.tolerant(Bool.self, forKey: .showYearBadge, default: d.showYearBadge)
        showQualityBadge = c.tolerant(Bool.self, forKey: .showQualityBadge, default: d.showQualityBadge)
        showDurationBadge = c.tolerant(Bool.self, forKey: .showDurationBadge, default: d.showDurationBadge)
        showHeroBanner = c.tolerant(Bool.self, forKey: .showHeroBanner, default: d.showHeroBanner)
        homeRows = c.contains(.homeRows)
            ? c.tolerantLossy([HomeRowConfig].self, forKey: .homeRows)
            : d.homeRows
        detailLayout = c.tolerant(DetailLayout.self, forKey: .detailLayout, default: d.detailLayout)
        hideSpoilers = c.tolerant(Bool.self, forKey: .hideSpoilers, default: d.hideSpoilers)
        subtitleSize = c.tolerant(TextSizeChoice.self, forKey: .subtitleSize, default: d.subtitleSize)
        // Percent migrates from the legacy 3-step size when absent
        // (item 15), exactly like textSizePercent above.
        subtitleSizePercent = min(max(
            c.tolerant(Int.self, forKey: .subtitleSizePercent,
                       default: Int((subtitleSize.scale * 100).rounded())),
            30), 200)
        // Keep the legacy step aligned with the percent so a
        // player still reading `subtitleSize.scale` and an older
        // build reading this save both stay close to the choice.
        subtitleSize = CustomizationSettings.nearestTextSize(
            percent: subtitleSizePercent)
        subtitleColorHex = c.tolerant(String.self, forKey: .subtitleColorHex, default: d.subtitleColorHex)
        subtitleBackground = c.tolerant(Bool.self, forKey: .subtitleBackground, default: d.subtitleBackground)
        subtitlePosition = c.tolerant(SubtitlePosition.self, forKey: .subtitlePosition, default: d.subtitlePosition)
        playerPreference = c.tolerant(PlayerPreference.self, forKey: .playerPreference, default: d.playerPreference)
        showSkipIntro = c.tolerant(Bool.self, forKey: .showSkipIntro, default: d.showSkipIntro)
        showNextEpisode = c.tolerant(Bool.self, forKey: .showNextEpisode, default: d.showNextEpisode)
        preferredQuality = c.tolerant(QualityPreference.self, forKey: .preferredQuality, default: d.preferredQuality)
        contentQualityRank = min(max(c.tolerant(Int.self, forKey: .contentQualityRank, default: d.contentQualityRank), 0), 4)
        contentHDRFilter = c.tolerant(String.self, forKey: .contentHDRFilter, default: d.contentHDRFilter)
        contentRemuxOnly = c.tolerant(Bool.self, forKey: .contentRemuxOnly, default: d.contentRemuxOnly)
        preferredAudioLanguage = c.tolerant(String.self, forKey: .preferredAudioLanguage, default: d.preferredAudioLanguage)
        preferredSubtitleLanguage = c.tolerant(String.self, forKey: .preferredSubtitleLanguage, default: d.preferredSubtitleLanguage)
        bufferSize = c.tolerant(BufferSizeChoice.self, forKey: .bufferSize, default: d.bufferSize)
        audioOutput = c.tolerant(AudioOutputPreference.self, forKey: .audioOutput, default: d.audioOutput)
        preferredAudioCodec = c.tolerant(AudioCodecPreference.self, forKey: .preferredAudioCodec, default: d.preferredAudioCodec)
        subtitleFormat = c.tolerant(SubtitleFormatPreference.self, forKey: .subtitleFormat, default: d.subtitleFormat)
        matchContentEnabled = c.tolerant(Bool.self, forKey: .matchContentEnabled, default: d.matchContentEnabled)
        panelPresentsDolbyVision = c.tolerant(Bool.self, forKey: .panelPresentsDolbyVision, default: d.panelPresentsDolbyVision)
        routeProfile7ToInfuse = c.tolerant(Bool.self, forKey: .routeProfile7ToInfuse, default: d.routeProfile7ToInfuse)
        dialogueBoost = c.tolerant(Bool.self, forKey: .dialogueBoost, default: d.dialogueBoost)
        loudnessNormalization = c.tolerant(Bool.self, forKey: .loudnessNormalization, default: d.loudnessNormalization)
        activeProvider = c.tolerant(AccountProvider.self, forKey: .activeProvider, default: d.activeProvider)
        traktSyncEnabled = c.tolerant(Bool.self, forKey: .traktSyncEnabled, default: d.traktSyncEnabled)
        traktScrobbleEnabled = c.tolerant(Bool.self, forKey: .traktScrobbleEnabled, default: d.traktScrobbleEnabled)
        traktPullEnabled = c.tolerant(Bool.self, forKey: .traktPullEnabled, default: d.traktPullEnabled)
        traktPushWatchedEnabled = c.tolerant(Bool.self, forKey: .traktPushWatchedEnabled, default: d.traktPushWatchedEnabled)
        tmdbSyncEnabled = c.tolerant(Bool.self, forKey: .tmdbSyncEnabled, default: d.tmdbSyncEnabled)
        traktWatchlistEnabled = c.tolerant(Bool.self, forKey: .traktWatchlistEnabled, default: d.traktWatchlistEnabled)
        streamSortOrder = c.tolerant(StreamSortOrder.self, forKey: .streamSortOrder, default: d.streamSortOrder)
        preferRemuxStreams = c.tolerant(Bool.self, forKey: .preferRemuxStreams, default: d.preferRemuxStreams)
        preferDolbyVision = c.tolerant(Bool.self, forKey: .preferDolbyVision, default: d.preferDolbyVision)
        maxStreamSizeGB = c.tolerant(Double.self, forKey: .maxStreamSizeGB, default: d.maxStreamSizeGB)
        subtitleOffsetMs = c.tolerant(Int.self, forKey: .subtitleOffsetMs, default: d.subtitleOffsetMs)
        audioOffsetMs = c.tolerant(Int.self, forKey: .audioOffsetMs, default: d.audioOffsetMs)
        showPlaybackStats = c.tolerant(Bool.self, forKey: .showPlaybackStats, default: d.showPlaybackStats)
        defaultPlaybackSpeed = c.tolerant(Double.self, forKey: .defaultPlaybackSpeed, default: d.defaultPlaybackSpeed)
        episodeNotificationsEnabled = c.tolerant(Bool.self, forKey: .episodeNotificationsEnabled, default: d.episodeNotificationsEnabled)
        kidsMaxCertification = c.tolerant(KidsMaxCertification.self, forKey: .kidsMaxCertification, default: d.kidsMaxCertification)
        showIMDbRating = c.tolerant(Bool.self, forKey: .showIMDbRating, default: d.showIMDbRating)
        showTraktRating = c.tolerant(Bool.self, forKey: .showTraktRating, default: d.showTraktRating)
        showTMDBRating = c.tolerant(Bool.self, forKey: .showTMDBRating, default: d.showTMDBRating)
        showRottenTomatoesRating = c.tolerant(Bool.self, forKey: .showRottenTomatoesRating, default: d.showRottenTomatoesRating)
        showMetacriticRating = c.tolerant(Bool.self, forKey: .showMetacriticRating, default: d.showMetacriticRating)
        trailerAutoplayOnFocus = c.tolerant(Bool.self, forKey: .trailerAutoplayOnFocus, default: d.trailerAutoplayOnFocus)
        showClock = c.tolerant(Bool.self, forKey: .showClock, default: d.showClock)
        splashEnabled = c.tolerant(Bool.self, forKey: .splashEnabled, default: d.splashEnabled)
        splashSoundEnabled = c.tolerant(Bool.self, forKey: .splashSoundEnabled, default: d.splashSoundEnabled)
        clockPosition = c.tolerant(ClockPosition.self, forKey: .clockPosition, default: d.clockPosition)
        posterFocusPreviewEnabled = c.tolerant(Bool.self, forKey: .posterFocusPreviewEnabled, default: d.posterFocusPreviewEnabled)
        // Trailer preview delay migration: older saves only had the
        // two legacy bools — either switched off means .off,
        // otherwise the new default (3 s).
        trailerPreviewDelay = c.tolerant(
            TrailerPreviewDelay.self, forKey: .trailerPreviewDelay,
            default: (trailerAutoplayOnFocus && posterFocusPreviewEnabled)
                ? d.trailerPreviewDelay : .off)
        showSmartTopRatedRow = c.tolerant(Bool.self, forKey: .showSmartTopRatedRow, default: d.showSmartTopRatedRow)
        showSmartUnwatchedRow = c.tolerant(Bool.self, forKey: .showSmartUnwatchedRow, default: d.showSmartUnwatchedRow)
        showSmartNewThisWeekRow = c.tolerant(Bool.self, forKey: .showSmartNewThisWeekRow, default: d.showSmartNewThisWeekRow)
        screensaverMinutes = c.tolerant(Int.self, forKey: .screensaverMinutes, default: d.screensaverMinutes)
        autoThemeEnabled = c.tolerant(Bool.self, forKey: .autoThemeEnabled, default: d.autoThemeEnabled)
        dayTheme = c.tolerant(AppTheme.self, forKey: .dayTheme, default: d.dayTheme)
        eveningTheme = c.tolerant(AppTheme.self, forKey: .eveningTheme, default: d.eveningTheme)
        dayThemeStartHour = c.tolerant(Int.self, forKey: .dayThemeStartHour, default: d.dayThemeStartHour)
        eveningThemeStartHour = c.tolerant(Int.self, forKey: .eveningThemeStartHour, default: d.eveningThemeStartHour)
        cinemaModeEnabled = c.tolerant(Bool.self, forKey: .cinemaModeEnabled, default: d.cinemaModeEnabled)
        smartSkipEnabled = c.tolerant(Bool.self, forKey: .smartSkipEnabled, default: d.smartSkipEnabled)
        smartSkipAutoApply = c.tolerant(Bool.self, forKey: .smartSkipAutoApply, default: d.smartSkipAutoApply)
        // Per-segment skip migration: older saves only had
        // showSkipIntro + smartSkipAutoApply.
        skipIntroEnabled = c.tolerant(Bool.self, forKey: .skipIntroEnabled, default: showSkipIntro)
        skipRecapEnabled = c.tolerant(Bool.self, forKey: .skipRecapEnabled, default: d.skipRecapEnabled)
        skipOutroEnabled = c.tolerant(Bool.self, forKey: .skipOutroEnabled, default: d.skipOutroEnabled)
        let legacyMode: SkipSegmentMode = smartSkipAutoApply ? .automatic : .manual
        skipIntroMode = c.tolerant(SkipSegmentMode.self, forKey: .skipIntroMode, default: legacyMode)
        skipRecapMode = c.tolerant(SkipSegmentMode.self, forKey: .skipRecapMode, default: legacyMode)
        skipOutroMode = c.tolerant(SkipSegmentMode.self, forKey: .skipOutroMode, default: legacyMode)
        autoMinQualityRank = c.tolerant(Int.self, forKey: .autoMinQualityRank, default: d.autoMinQualityRank)
        autoMaxQualityRank = c.tolerant(Int.self, forKey: .autoMaxQualityRank, default: d.autoMaxQualityRank)
        autoOnly4KRemux = c.tolerant(Bool.self, forKey: .autoOnly4KRemux, default: d.autoOnly4KRemux)
        autoExcludeLowQuality = c.tolerant(Bool.self, forKey: .autoExcludeLowQuality, default: d.autoExcludeLowQuality)
        autoPreferredHDR = c.tolerant(AutoHDRPreference.self, forKey: .autoPreferredHDR, default: d.autoPreferredHDR)
        // Schema migration (item 16): older saves have no version
        // key. They load through the tolerant fields above and are
        // stamped current; they are never rejected or reset.
        settingsSchemaVersion = 2
        // Clean-poster one-time migration: a save without the flag
        // predates clean posters, so badges/title-under-poster go
        // off once. Newer saves carry the flag and keep whatever
        // the user chose afterwards.
        let cleanApplied = c.tolerant(
            Bool.self, forKey: .cleanPosterMigrationApplied,
            default: false)
        if !cleanApplied {
            showPosterTitle = false
            showRatingBadge = false
            showYearBadge = false
            showQualityBadge = false
            showDurationBadge = false
        }
        cleanPosterMigrationApplied = true
        // Top-bar one-time migration (approved 2026-12-22): saves
        // without the flag switch to the top bar once.
        let topBarApplied = c.tolerant(
            Bool.self, forKey: .topBarMigrationApplied,
            default: false)
        if !topBarApplied {
            navigationStyle = .topBar
        }
        topBarMigrationApplied = true
        // Stream-order one-time migration: a pre-flag save's
        // `.smart` was the old default (untouched or not, it
        // cannot be told apart), so it becomes `.addonOrder`
        // once. Quality/size were never defaults and are kept.
        let streamOrderApplied = c.tolerant(
            Bool.self, forKey: .streamOrderMigrationApplied,
            default: false)
        if !streamOrderApplied, streamSortOrder == .smart {
            streamSortOrder = .addonOrder
        }
        streamOrderMigrationApplied = true
        // Spoiler-default one-time migration: pre-flag saves
        // reset to OFF once; only an explicit user toggle
        // after this build turns protection on.
        let hideSpoilersApplied = c.tolerant(
            Bool.self, forKey: .hideSpoilersMigrationApplied,
            default: false)
        if !hideSpoilersApplied {
            hideSpoilers = false
        }
        hideSpoilersMigrationApplied = true
        // Range-clamp numerics: tolerant decoding accepts the
        // value, but a corrupt/imported save must not hand
        // layout/player math an absurd magnitude.
        oledBlackIntensity = min(max(oledBlackIntensity, 0), 1)
        maxStreamSizeGB = min(max(maxStreamSizeGB, 0), 500)
        subtitleOffsetMs = min(max(subtitleOffsetMs, -60_000), 60_000)
        audioOffsetMs = min(max(audioOffsetMs, -60_000), 60_000)
        defaultPlaybackSpeed = min(max(defaultPlaybackSpeed, 0.25), 4)
        screensaverMinutes = min(max(screensaverMinutes, 0), 240)
        dayThemeStartHour = min(max(dayThemeStartHour, 0), 23)
        eveningThemeStartHour = min(max(eveningThemeStartHour, 0), 23)
        autoMinQualityRank = min(max(autoMinQualityRank, 0), 4)
        autoMaxQualityRank = min(max(autoMaxQualityRank, 0), 4)
    }
}

// MARK: - Profile avatars (Rakan's own uploaded images)

/// One ready-made profile avatar: a miniature cinematic poster scene
/// (no characters) embedded as a base64 JPEG in
/// `ProfileAvatarImages.swift`, so the project stays text-only for
/// GitHub snapshot pushes. `symbol`/gradient are only the fallback if
/// image decoding ever fails (see `ProfileAvatarView`).
struct ProfileAvatar: Identifiable, Hashable {
    var id: String
    var nameArabic: String
    var nameEnglish: String
    var symbol: String
    var gradientStartHex: String
    var gradientEndHex: String
}

enum ProfileAvatars {
    /// Rakan's own avatar images (uploaded 2026-12-22):
    /// Batman x4, Patrick Jane x4, silhouette scenes and the
    /// gaming cat. Images live in
    /// `ProfileAvatarImages.base64ByID`, keyed by id.
    static let all: [ProfileAvatar] = [
        ProfileAvatar(id: "batmanBats", nameArabic: "باتمان والخفافيش", nameEnglish: "Batman Bats",
                      symbol: "moon.fill",
                      gradientStartHex: "#111827", gradientEndHex: "#6B7280"),
        ProfileAvatar(id: "batmanCoffee", nameArabic: "باتمان القهوة", nameEnglish: "Batman Coffee",
                      symbol: "cup.and.saucer.fill",
                      gradientStartHex: "#1C1917", gradientEndHex: "#78716C"),
        ProfileAvatar(id: "batmanRuins", nameArabic: "باتمان الأنقاض", nameEnglish: "Batman Ruins",
                      symbol: "building.2.fill",
                      gradientStartHex: "#111827", gradientEndHex: "#9CA3AF"),
        ProfileAvatar(id: "batmanCity", nameArabic: "باتمان المدينة", nameEnglish: "Batman City",
                      symbol: "building.2.crop.circle.fill",
                      gradientStartHex: "#1E293B", gradientEndHex: "#F59E0B"),
        ProfileAvatar(id: "patrickJane1", nameArabic: "المحقق", nameEnglish: "The Mentalist",
                      symbol: "magnifyingglass",
                      gradientStartHex: "#1C1917", gradientEndHex: "#A8A29E"),
        ProfileAvatar(id: "patrickJane2", nameArabic: "ابتسامة المحقق", nameEnglish: "Mentalist Smile",
                      symbol: "face.smiling.fill",
                      gradientStartHex: "#111827", gradientEndHex: "#D6D3D1"),
        ProfileAvatar(id: "patrickJane3", nameArabic: "استرخاء المحقق", nameEnglish: "Mentalist Relaxed",
                      symbol: "sofa.fill",
                      gradientStartHex: "#365314", gradientEndHex: "#A3B18A"),
        ProfileAvatar(id: "patrickJane4", nameArabic: "ضحكة المحقق", nameEnglish: "Mentalist Grin",
                      symbol: "theatermasks.fill",
                      gradientStartHex: "#1C1917", gradientEndHex: "#E7E5E4"),
        ProfileAvatar(id: "forestSilhouette", nameArabic: "غابة الضباب", nameEnglish: "Foggy Forest",
                      symbol: "tree.fill",
                      gradientStartHex: "#042F2E", gradientEndHex: "#5EEAD4"),
        ProfileAvatar(id: "duskSilhouette", nameArabic: "غسق الطريق", nameEnglish: "Dusk Road",
                      symbol: "sunset.fill",
                      gradientStartHex: "#1E3A8A", gradientEndHex: "#93C5FD"),
        ProfileAvatar(id: "meadowSilhouette", nameArabic: "مرج الجبال", nameEnglish: "Mountain Meadow",
                      symbol: "mountain.2.fill",
                      gradientStartHex: "#365314", gradientEndHex: "#FDE68A"),
        ProfileAvatar(id: "gamingCat", nameArabic: "قط القيمر", nameEnglish: "Gaming Cat",
                      symbol: "cat.fill",
                      gradientStartHex: "#7C2D12", gradientEndHex: "#FB923C"),
        ProfileAvatar(id: "fjordSilhouette", nameArabic: "مضيق الجبال", nameEnglish: "Mountain Fjord",
                      symbol: "water.waves",
                      gradientStartHex: "#0C4A6E", gradientEndHex: "#BAE6FD"),
        ProfileAvatar(id: "citySilhouette", nameArabic: "مدينة الليل", nameEnglish: "Night City",
                      symbol: "building.2.fill",
                      gradientStartHex: "#111827", gradientEndHex: "#FACC15"),
    ]

    /// Earlier avatar sets, kept only so saved profiles migrate by
    /// index to the scene set instead of breaking or collapsing onto
    /// the default avatar. First list: the cancelled character set;
    /// second: the original icon set.
    static let legacyIDListsInOrder: [[String]] = [
        ["neonCity", "desertSun", "stormWave", "volcano", "aurora",
         "moonCastle", "canyonTrain", "speedRace", "boxingRing",
         "stormShip", "spaceStation", "jungleTemple", "tokyoAlley",
         "dawnBalloons", "lighthouse", "goldenField", "oceanDepths",
         "neonMotorcycle", "westernTown", "crystalCave"],
        ["spaceKnight", "wizard", "detective", "maskedHero", "pirate",
         "samurai", "count", "astronaut", "sheriff", "knight",
         "ninja", "warriorPrincess", "monsterHunter", "scientist",
         "adventurer", "pilot", "diver", "cyborg", "ringmaster",
         "mecha"],
        ["flash", "moon", "star", "planet", "rocket",
         "popcorn", "film", "camera", "masks", "crown",
         "falcon", "wolf", "lion", "owl", "robot",
         "ghost", "wave", "mountain", "palm", "coffee"]
    ]

    /// All legacy IDs flattened (membership checks during decoding).
    static var legacyIDsInOrder: [String] {
        legacyIDListsInOrder.flatMap { $0 }
    }

    /// Fallback symbols of the cancelled character set, in order, so
    /// symbol-only saved profiles still migrate by index.
    static let legacySymbolsInOrder: [String] = [
        "bolt.shield.fill", "wand.and.stars", "magnifyingglass",
        "theatermasks.fill", "sailboat.fill", "sun.max.fill",
        "moon.stars.fill", "star.circle.fill", "seal.fill",
        "shield.lefthalf.filled", "eye.fill", "crown.fill",
        "pawprint.fill", "flask.fill", "safari.fill", "airplane",
        "fish.fill", "cpu.fill", "ticket.fill", "gearshape.2.fill"
    ]

    /// Resolves any stored avatar ID (current, legacy, or unknown) to
    /// a current avatar. Legacy IDs from either earlier set map by
    /// index: spaceKnight/flash→neonCity, …, mecha/coffee→crystalCave.
    static func migratedAvatar(id stored: String) -> ProfileAvatar {
        if let current = all.first(where: { $0.id == stored }) {
            return current
        }
        for legacyIDs in legacyIDListsInOrder {
            if let index = legacyIDs.firstIndex(of: stored) {
                return all[index % all.count]
            }
        }
        return all[0]
    }

    static func avatar(id: String) -> ProfileAvatar {
        migratedAvatar(id: id)
    }

    /// First avatar not already used by another profile (auto-assign for
    /// new profiles); wraps to the start when all are taken.
    static func nextUnused(usedIDs: Set<String>) -> ProfileAvatar {
        all.first { !usedIDs.contains($0.id) } ?? all[usedIDs.count % all.count]
    }
}

// MARK: - Continue watching item

/// A title with saved playback progress, including progress pulled from
/// Trakt (e.g. watched in Infuse) for titles not in the local library.
/// `videoID` is the playable item (movie id or episode id); `metaID`
/// reopens the detail page.
struct ContinueItem: Codable, Identifiable, Hashable {
    var videoID: String
    var metaID: String
    var type: String
    var name: String
    var poster: String? = nil
    var progress: Double = 0          // 0...1
    var updatedAt: Double = 0         // epoch seconds of last progress
    var id: String { videoID }
}

/// One local viewing session, for viewing statistics. Recorded when
/// internal playback ends; Infuse sessions are covered by Trakt stats.
struct WatchEvent: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var videoID: String
    var metaID: String
    var type: String
    var name: String
    var genres: [String] = []
    var seconds: Double = 0
    var completed: Bool = false
    var date: Double = Date().timeIntervalSince1970
}

/// Last chosen server/stream signature per title (ذاكرة السيرفر).
/// Signature is quality/HDR/codec/audio based, not the URL (URLs
/// expire); audio/subtitle choices restore with it.
struct ServerMemory: Codable, Hashable {
    var signature: String
    var addonName: String
    var audioLabel: String?
    var subtitleLanguage: String?
    /// Chosen subtitle file remembered per title (اختيار ملف الترجمة).
    var subtitleURL: String?
    var subtitleLabel: String?
    var updatedAt: Double = Date().timeIntervalSince1970
}

/// Learned segment marks per show (smart skip). Recap/intro ends are
/// seconds from start; outro start is seconds before the end.
/// Learned from the user's own skip/seek actions over time and
/// averaged per segment so one odd seek does not ruin a mark.
struct SkipMarks: Codable, Hashable {
    var recapEndSeconds: Double?
    var introEndSeconds: Double?
    var outroStartBeforeEndSeconds: Double?
    /// Legacy shared sample count (intro learning before recap existed).
    var samples: Int = 0
    var recapSamples: Int = 0
    var introSamples: Int = 0
    var outroSamples: Int = 0

    init() {}

    /// Tolerant decoding: marks saved before recap/per-segment sample
    /// counts existed still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        recapEndSeconds = c.tolerantOptional(Double.self, forKey: .recapEndSeconds)
        introEndSeconds = c.tolerantOptional(Double.self, forKey: .introEndSeconds)
        outroStartBeforeEndSeconds = c.tolerantOptional(
            Double.self, forKey: .outroStartBeforeEndSeconds)
        samples = c.tolerant(Int.self, forKey: .samples, default: 0)
        recapSamples = c.tolerant(Int.self, forKey: .recapSamples, default: 0)
        introSamples = c.tolerant(Int.self, forKey: .introSamples, default: samples)
        outroSamples = c.tolerant(Int.self, forKey: .outroSamples, default: 0)
    }
}

// MARK: - Profile

/// Each profile carries its own settings/theme, library and collections.
struct Profile: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    /// Built-in avatar ID from `ProfileAvatars.all` (auto-assigned).
    var avatarID: String = ProfileAvatars.all[0].id
    /// Legacy field from the first scaffold; kept for tolerant decoding
    /// of older saved JSON and migrated to `avatarID` on load.
    var avatarSymbol: String = "person.crop.circle.fill"
    var settings: CustomizationSettings = CustomizationSettings()
    var library: [MediaCollection.Item] = []
    var collections: [MediaCollection] = []
    var watchedVideoIDs: [String] = []
    var progress: [String: Double] = [:]   // videoID -> 0...1
    /// Epoch seconds when each progress value was last written (locally
    /// or from Trakt) — newest wins when merging with Trakt playback.
    var progressUpdatedAt: [String: Double] = [:]
    /// Continue-watching titles with metadata (incl. Trakt/Infuse ones).
    var continueItems: [ContinueItem] = []
    /// أبغى أشوفه watchlist, synced with Trakt when connected.
    var watchlist: [MediaCollection.Item] = []
    /// Meta IDs known to be on the Trakt watchlist at last sync, so
    /// removals made on Trakt/Infuse propagate back (and vice versa).
    var watchlistSyncedIDs: [String] = []
    /// Local viewing sessions for statistics (capped, newest last).
    var watchHistory: [WatchEvent] = []
    /// Per-title subtitle/audio offsets in ms, keyed by videoID.
    var subtitleOffsetsMs: [String: Int] = [:]
    var audioOffsetsMs: [String: Int] = [:]
    /// Kids profile: settings locked behind a parent PIN, certification
    /// filter applied, leaving the profile requires a PIN (when set).
    var isKidsProfile: Bool = false
    /// Legacy personal star ratings (1...5) by metaID, synced to
    /// Trakt. Kept for compatibility; the UI now uses verdicts.
    var personalRatings: [String: Int] = [:]
    /// Like/dislike verdicts by metaID (replaces star UI).
    /// Trakt: like = 10, dislike = 2 (see PersonalVerdict).
    var verdicts: [String: PersonalVerdict] = [:]
    /// Server memory by metaID.
    var serverMemory: [String: ServerMemory] = [:]
    /// Learned skip marks by show metaID.
    var skipMarks: [String: SkipMarks] = [:]

    var avatar: ProfileAvatar { ProfileAvatars.avatar(id: avatarID) }

    init(name: String, avatarID: String = ProfileAvatars.all[0].id) {
        self.name = name
        self.avatarID = avatarID
        self.avatarSymbol = ProfileAvatars.avatar(id: avatarID).symbol
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, avatarID, avatarSymbol, settings, library,
             collections, watchedVideoIDs, progress, progressUpdatedAt,
             continueItems, watchlist, watchlistSyncedIDs, watchHistory,
             subtitleOffsetsMs, audioOffsetsMs, isKidsProfile, personalRatings,
             verdicts, serverMemory, skipMarks
    }

    /// Tolerant decoding: profiles saved before avatars existed (only
    /// `avatarSymbol`) still load; legacy avatar IDs from either
    /// earlier set migrate by index to the scene set; a legacy
    /// fallback symbol migrates by index too; anything else falls
    /// back to the first avatar and AppStore re-assigns duplicates.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.tolerant(String.self, forKey: .id, default: UUID().uuidString)
        name = c.tolerant(String.self, forKey: .name, default: "ملف")
        avatarSymbol = c.tolerant(String.self, forKey: .avatarSymbol,
                                  default: "person.crop.circle.fill")
        if let stored = c.tolerantOptional(String.self, forKey: .avatarID),
           ProfileAvatars.all.contains(where: { $0.id == stored })
            || ProfileAvatars.legacyIDsInOrder.contains(stored) {
            avatarID = ProfileAvatars.migratedAvatar(id: stored).id
        } else if let index = ProfileAvatars.legacySymbolsInOrder
            .firstIndex(of: avatarSymbol), index < ProfileAvatars.all.count {
            avatarID = ProfileAvatars.all[index].id
        } else {
            avatarID = ProfileAvatars.all[0].id
        }
        settings = c.tolerant(CustomizationSettings.self, forKey: .settings,
                              default: CustomizationSettings())
        library = c.tolerantLossy([MediaCollection.Item].self, forKey: .library)
        collections = c.tolerantLossy([MediaCollection].self, forKey: .collections)
        watchedVideoIDs = c.tolerant([String].self, forKey: .watchedVideoIDs, default: [])
        progress = c.tolerant([String: Double].self, forKey: .progress, default: [:])
        progressUpdatedAt = c.tolerant([String: Double].self, forKey: .progressUpdatedAt, default: [:])
        continueItems = c.tolerantLossy([ContinueItem].self, forKey: .continueItems)
        watchlist = c.tolerantLossy([MediaCollection.Item].self, forKey: .watchlist)
        watchlistSyncedIDs = c.tolerant([String].self, forKey: .watchlistSyncedIDs, default: [])
        watchHistory = c.tolerantLossy([WatchEvent].self, forKey: .watchHistory)
        subtitleOffsetsMs = c.tolerant([String: Int].self, forKey: .subtitleOffsetsMs, default: [:])
        audioOffsetsMs = c.tolerant([String: Int].self, forKey: .audioOffsetsMs, default: [:])
        isKidsProfile = c.tolerant(Bool.self, forKey: .isKidsProfile, default: false)
        personalRatings = c.tolerant([String: Int].self, forKey: .personalRatings, default: [:])
        if let saved = c.tolerantOptional(
            [String: PersonalVerdict].self, forKey: .verdicts) {
            verdicts = saved
        } else {
            // Migrate legacy stars: 4-5 like, 1-2 dislike, 3 neutral.
            verdicts = personalRatings.compactMapValues {
                PersonalVerdict(stars: $0)
            }
        }
        serverMemory = c.tolerant([String: ServerMemory].self, forKey: .serverMemory, default: [:])
        skipMarks = c.tolerant([String: SkipMarks].self, forKey: .skipMarks, default: [:])
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(avatarID, forKey: .avatarID)
        try c.encode(avatar.symbol, forKey: .avatarSymbol)
        try c.encode(settings, forKey: .settings)
        try c.encode(library, forKey: .library)
        try c.encode(collections, forKey: .collections)
        try c.encode(watchedVideoIDs, forKey: .watchedVideoIDs)
        try c.encode(progress, forKey: .progress)
        try c.encode(progressUpdatedAt, forKey: .progressUpdatedAt)
        try c.encode(continueItems, forKey: .continueItems)
        try c.encode(watchlist, forKey: .watchlist)
        try c.encode(watchlistSyncedIDs, forKey: .watchlistSyncedIDs)
        try c.encode(watchHistory, forKey: .watchHistory)
        try c.encode(subtitleOffsetsMs, forKey: .subtitleOffsetsMs)
        try c.encode(audioOffsetsMs, forKey: .audioOffsetsMs)
        try c.encode(isKidsProfile, forKey: .isKidsProfile)
        try c.encode(personalRatings, forKey: .personalRatings)
        try c.encode(verdicts, forKey: .verdicts)
        try c.encode(serverMemory, forKey: .serverMemory)
        try c.encode(skipMarks, forKey: .skipMarks)
    }
}

// MARK: - Tolerant Codable for nested persisted structs (item 16)
//
// Synthesized Decodable ignores property defaults: a non-optional
// field added in a newer build (isHidden, updatedAt, …) makes every
// older save throw, which used to cascade into a full data reset.
// These explicit implementations default every missing/bad field.
// They live in extensions so memberwise initializers stay available.

extension HomeRowConfig {
    private enum CodingKeys: String, CodingKey {
        case id, kind, title, isHidden, addonManifestURL
        case catalogType, catalogID, collectionID
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.tolerant(String.self, forKey: .id, default: "")
        // Unknown kind (newer build): throw so the lossy array drops
        // just this row instead of inventing a wrong row type.
        guard let decodedKind = c.tolerantOptional(
            Kind.self, forKey: .kind) else {
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c,
                debugDescription: "Unknown home row kind")
        }
        kind = decodedKind
        title = c.tolerant(String.self, forKey: .title, default: "")
        isHidden = c.tolerant(Bool.self, forKey: .isHidden,
                              default: false)
        addonManifestURL = c.tolerantOptional(
            String.self, forKey: .addonManifestURL)
        catalogType = c.tolerantOptional(String.self,
                                         forKey: .catalogType)
        catalogID = c.tolerantOptional(String.self, forKey: .catalogID)
        collectionID = c.tolerantOptional(String.self,
                                          forKey: .collectionID)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(title, forKey: .title)
        try c.encode(isHidden, forKey: .isHidden)
        try c.encodeIfPresent(addonManifestURL,
                              forKey: .addonManifestURL)
        try c.encodeIfPresent(catalogType, forKey: .catalogType)
        try c.encodeIfPresent(catalogID, forKey: .catalogID)
        try c.encodeIfPresent(collectionID, forKey: .collectionID)
    }
}

extension MediaCollection {
    private enum CodingKeys: String, CodingKey { case id, name, items }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.tolerant(String.self, forKey: .id,
                        default: UUID().uuidString)
        name = c.tolerant(String.self, forKey: .name, default: "")
        items = c.tolerantLossy([Item].self, forKey: .items)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(items, forKey: .items)
    }
}

extension MediaCollection.Item {
    private enum CodingKeys: String, CodingKey {
        case metaID, type, name, poster, addedAt, year, rating
        case background, overview, genres, runtimeMinutes
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        metaID = c.tolerant(String.self, forKey: .metaID, default: "")
        type = c.tolerant(String.self, forKey: .type, default: "movie")
        name = c.tolerant(String.self, forKey: .name, default: "")
        poster = c.tolerantOptional(String.self, forKey: .poster)
        addedAt = c.tolerantOptional(Double.self, forKey: .addedAt)
        year = c.tolerantOptional(Int.self, forKey: .year)
        rating = c.tolerantOptional(Double.self, forKey: .rating)
        background = c.tolerantOptional(String.self,
                                        forKey: .background)
        overview = c.tolerantOptional(String.self, forKey: .overview)
        genres = c.tolerantOptional([String].self, forKey: .genres)
        runtimeMinutes = c.tolerantOptional(Int.self,
                                            forKey: .runtimeMinutes)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(metaID, forKey: .metaID)
        try c.encode(type, forKey: .type)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encodeIfPresent(addedAt, forKey: .addedAt)
        try c.encodeIfPresent(year, forKey: .year)
        try c.encodeIfPresent(rating, forKey: .rating)
        try c.encodeIfPresent(background, forKey: .background)
        try c.encodeIfPresent(overview, forKey: .overview)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(runtimeMinutes, forKey: .runtimeMinutes)
    }
}

extension ContinueItem {
    private enum CodingKeys: String, CodingKey {
        case videoID, metaID, type, name, poster, progress, updatedAt
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        videoID = c.tolerant(String.self, forKey: .videoID, default: "")
        metaID = c.tolerant(String.self, forKey: .metaID,
                            default: videoID)
        type = c.tolerant(String.self, forKey: .type, default: "movie")
        name = c.tolerant(String.self, forKey: .name, default: "")
        poster = c.tolerantOptional(String.self, forKey: .poster)
        progress = min(max(c.tolerant(Double.self, forKey: .progress,
                              default: 0), 0), 1)
        updatedAt = c.tolerant(Double.self, forKey: .updatedAt,
                               default: 0)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(videoID, forKey: .videoID)
        try c.encode(metaID, forKey: .metaID)
        try c.encode(type, forKey: .type)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encode(progress, forKey: .progress)
        try c.encode(updatedAt, forKey: .updatedAt)
    }
}

extension WatchEvent {
    private enum CodingKeys: String, CodingKey {
        case id, videoID, metaID, type, name, genres, seconds
        case completed, date
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.tolerant(String.self, forKey: .id,
                        default: UUID().uuidString)
        videoID = c.tolerant(String.self, forKey: .videoID, default: "")
        metaID = c.tolerant(String.self, forKey: .metaID,
                            default: videoID)
        type = c.tolerant(String.self, forKey: .type, default: "movie")
        name = c.tolerant(String.self, forKey: .name, default: "")
        genres = c.tolerant([String].self, forKey: .genres, default: [])
        seconds = min(max(c.tolerant(Double.self, forKey: .seconds,
                                     default: 0), 0), 86_400)
        completed = c.tolerant(Bool.self, forKey: .completed,
                               default: false)
        date = c.tolerant(Double.self, forKey: .date, default: 0)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(videoID, forKey: .videoID)
        try c.encode(metaID, forKey: .metaID)
        try c.encode(type, forKey: .type)
        try c.encode(name, forKey: .name)
        try c.encode(genres, forKey: .genres)
        try c.encode(seconds, forKey: .seconds)
        try c.encode(completed, forKey: .completed)
        try c.encode(date, forKey: .date)
    }
}

extension ServerMemory {
    private enum CodingKeys: String, CodingKey {
        case signature, addonName, audioLabel, subtitleLanguage
        case subtitleURL, subtitleLabel, updatedAt
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        signature = c.tolerant(String.self, forKey: .signature,
                               default: "")
        addonName = c.tolerant(String.self, forKey: .addonName,
                               default: "")
        audioLabel = c.tolerantOptional(String.self,
                                        forKey: .audioLabel)
        subtitleLanguage = c.tolerantOptional(
            String.self, forKey: .subtitleLanguage)
        subtitleURL = c.tolerantOptional(String.self,
                                         forKey: .subtitleURL)
        subtitleLabel = c.tolerantOptional(String.self,
                                           forKey: .subtitleLabel)
        updatedAt = c.tolerant(Double.self, forKey: .updatedAt,
                               default: 0)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(signature, forKey: .signature)
        try c.encode(addonName, forKey: .addonName)
        try c.encodeIfPresent(audioLabel, forKey: .audioLabel)
        try c.encodeIfPresent(subtitleLanguage,
                              forKey: .subtitleLanguage)
        try c.encodeIfPresent(subtitleURL, forKey: .subtitleURL)
        try c.encodeIfPresent(subtitleLabel, forKey: .subtitleLabel)
        try c.encode(updatedAt, forKey: .updatedAt)
    }
}

// MARK: - Theme palette

struct ThemePalette {
    var background: Color
    var surface: Color
    /// Stronger surface for pills/cards that must read as a
    /// distinct layer over `background` (theme-tinted, unlike
    /// the old neutral white wash that looked identical in
    /// every theme).
    var surfaceElevated: Color
    /// Accent tint washed over backgrounds/surfaces. Glass
    /// and Cinematic carry a visible wash; Dark/OLED keep it
    /// near-zero so they stay elegant-black (item 18) while
    /// still reacting to an accent change.
    var accentWash: Color
    var accent: Color
    var primaryText: Color
    var secondaryText: Color
    // Theme character values (see AppTheme). Views should consume
    // these instead of hard-coding radius/focus behaviour.
    var theme: AppTheme
    var backgroundGradient: [Color]
    var cardCornerRadius: CGFloat
    var focusScale: CGFloat
    var focusAnimationDuration: Double
    var focusBorderWidth: CGFloat
    /// Cursor/focus ring colour. The accent changes ONLY this (and
    /// the glow); text under the cursor keeps `focusTextColor`,
    /// which is always the normal primary text colour.
    var focusRingColor: Color
    var focusGlowColor: Color
    var focusTextColor: Color
    /// Fill behind a focused row: a NEUTRAL light wash. The accent
    /// is cursor-only (ring + glow); it never tints fills or text,
    /// so changing the accent cannot hurt text contrast.
    var focusFillColor: Color
    /// Cursor colour aliases — the ONLY places the accent belongs.
    /// Views must not use `accent` for text or fills.
    var cursorColor: Color { focusRingColor }
    var cursorGlowColor: Color { focusGlowColor }

    init(settings: CustomizationSettings) {
        let theme = settings.effectiveTheme()
        self.theme = theme
        accent = Color(hex: settings.accentHexOrDefault) ?? .orange
        primaryText = .white
        focusTextColor = .white
        focusRingColor = accent
        focusGlowColor = accent.opacity(theme.focusGlowOpacity)
        cardCornerRadius = theme.cardCornerRadius
        focusScale = theme.focusScale
        focusAnimationDuration = theme.focusAnimationDuration
        focusBorderWidth = theme.focusBorderWidth
        // Every theme must be unmistakable at a glance. These
        // values only matter because RootView/HomeView now
        // actually paint backgroundGradient/surface/accentWash
        // (they used to hard-code black + white glass over the
        // palette, so switching themes changed nothing).
        switch theme {
        case .dark:
            background = Color(red: 0.04, green: 0.05, blue: 0.09)
            backgroundGradient = [Color(red: 0.08, green: 0.10, blue: 0.18),
                                  Color(red: 0.02, green: 0.02, blue: 0.05)]
            surface = Color(red: 0.13, green: 0.16, blue: 0.26)
                .opacity(0.55)
            surfaceElevated = Color(red: 0.16, green: 0.20, blue: 0.33)
                .opacity(0.72)
            secondaryText = Color.white.opacity(0.68)
        case .oledBlack:
            background = .black
            backgroundGradient = [.black, .black]
            surface = Color.white.opacity(0.06)
            surfaceElevated = Color.white.opacity(0.11)
            secondaryText = Color.white.opacity(0.70)
        case .glass:
            background = Color(red: 0.10, green: 0.14, blue: 0.24)
            backgroundGradient = [Color(red: 0.22, green: 0.30, blue: 0.52),
                                  Color(red: 0.06, green: 0.08, blue: 0.18)]
            surface = Color.white.opacity(0.18)
            surfaceElevated = Color.white.opacity(0.28)
            secondaryText = Color.white.opacity(0.78)
        case .cinematic:
            // Evening theme: warm amber room, unmistakably
            // different from Dark's navy and Glass's blue.
            background = Color(red: 0.13, green: 0.07, blue: 0.04)
            backgroundGradient = [Color(red: 0.30, green: 0.16, blue: 0.07),
                                  Color(red: 0.07, green: 0.03, blue: 0.02)]
            surface = Color(red: 0.32, green: 0.20, blue: 0.12)
                .opacity(0.72)
            surfaceElevated = Color(red: 0.42, green: 0.26, blue: 0.15)
                .opacity(0.82)
            secondaryText = Color.white.opacity(0.82)
        }
        accentWash = accent.opacity(
            max(theme.accentSurfaceWashOpacity, 0.04))
        // Focus fill: neutral wash lifted by the theme's
        // accent wash, so Glass/Cinematic focus reads warmer/
        // brighter than Dark/OLED without hurting contrast.
        focusFillColor = Color.white.opacity(
            0.12 + theme.accentSurfaceWashOpacity)
        if let hex = settings.backgroundHex, let custom = Color(hex: hex) {
            background = custom
            backgroundGradient = [custom, custom]
        }
        // OLED extra-black overrides the background (not surfaces,
        // so cards stay readable). Intensity 1.0 = true black.
        if settings.oledExtraBlack {
            let intensity = min(max(settings.oledBlackIntensity, 0), 1)
            if intensity >= 0.99 {
                background = .black
                backgroundGradient = [.black, .black]
                accentWash = .clear  // true black: pixels off
            } else if intensity >= 0.7 {
                background = Color(red: 0.012, green: 0.012, blue: 0.016)
                backgroundGradient = [background, .black]
            } else {
                background = Color(red: 0.03, green: 0.03, blue: 0.04)
                backgroundGradient = [background, .black]
            }
        }
    }
}

extension Color {
    /// Parses "#RRGGBB" / "RRGGBB". Returns nil on anything else.
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt64(s, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
    }
}

/// Accent/background presets offered in settings (custom hex also supported).
struct ColorPreset: Identifiable {
    var name: String
    var hex: String?
    var id: String { name }
}

enum ColorPresets {
    static let accents: [ColorPreset] = [
        ColorPreset(name: "كهرماني", hex: "#FFB43C"),
        ColorPreset(name: "أحمر سينمائي", hex: "#E50914"),
        ColorPreset(name: "بنفسجي", hex: "#8B5CF6"),
        ColorPreset(name: "أزرق", hex: "#2E7CF6"),
        ColorPreset(name: "أخضر", hex: "#22C55E"),
        ColorPreset(name: "وردي", hex: "#EC4899"),
        ColorPreset(name: "ذهبي", hex: "#D4AF37"),
        ColorPreset(name: "سماوي", hex: "#22D3EE")
    ]
    static let backgrounds: [ColorPreset] = [
        ColorPreset(name: "حسب الثيم", hex: nil),
        ColorPreset(name: "أسود", hex: "#000000"),
        ColorPreset(name: "كحلي", hex: "#0B1026"),
        ColorPreset(name: "عنابي", hex: "#1D0A12"),
        ColorPreset(name: "أخضر داكن", hex: "#07160F"),
        ColorPreset(name: "رمادي", hex: "#16181D")
    ]
}
