import SwiftUI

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
    /// Score every stream against the ranking preferences (default).
    case smart
    case quality
    case size
    /// Keep add-on grouping/order exactly as returned.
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
    // Language & appearance
    var language: AppLanguage = .arabic
    var theme: AppTheme = .dark
    var accentHex: String = "#FFB43C"          // Wamda amber
    var backgroundHex: String? = nil           // nil = theme default
    var navigationStyle: NavigationStyle = .sidebar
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
    var hideSpoilers: Bool = true

    // Subtitles
    var subtitleSize: TextSizeChoice = .standard
    var subtitleColorHex: String = "#FFFFFF"
    var subtitleBackground: Bool = true
    var subtitlePosition: SubtitlePosition = .bottom

    // Playback
    var playerPreference: PlayerPreference = .auto
    var showSkipIntro: Bool = true
    var showNextEpisode: Bool = true
    var preferredQuality: QualityPreference = .auto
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

    // Stream ranking (smart auto-select)
    var streamSortOrder: StreamSortOrder = .smart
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
        language = try c.decodeIfPresent(AppLanguage.self, forKey: .language) ?? d.language
        theme = try c.decodeIfPresent(AppTheme.self, forKey: .theme) ?? d.theme
        accentHex = try c.decodeIfPresent(String.self, forKey: .accentHex) ?? d.accentHex
        backgroundHex = try c.decodeIfPresent(String.self, forKey: .backgroundHex) ?? d.backgroundHex
        navigationStyle = try c.decodeIfPresent(NavigationStyle.self, forKey: .navigationStyle) ?? d.navigationStyle
        posterShape = try c.decodeIfPresent(PosterShape.self, forKey: .posterShape) ?? d.posterShape
        posterSize = try c.decodeIfPresent(PosterSize.self, forKey: .posterSize) ?? d.posterSize
        posterQuality = try c.decodeIfPresent(PosterQuality.self, forKey: .posterQuality) ?? d.posterQuality
        detailArtworkMaxQuality = try c.decodeIfPresent(Bool.self, forKey: .detailArtworkMaxQuality) ?? d.detailArtworkMaxQuality
        fontChoice = try c.decodeIfPresent(FontChoice.self, forKey: .fontChoice) ?? d.fontChoice
        textSize = try c.decodeIfPresent(TextSizeChoice.self, forKey: .textSize) ?? d.textSize
        // Percent migrates from the legacy 3-step size when absent.
        textSizePercent = min(max(
            try c.decodeIfPresent(Int.self, forKey: .textSizePercent)
                ?? Int((textSize.scale * 100).rounded()), 30), 200)
        oledExtraBlack = try c.decodeIfPresent(Bool.self, forKey: .oledExtraBlack) ?? d.oledExtraBlack
        oledBlackIntensity = try c.decodeIfPresent(Double.self, forKey: .oledBlackIntensity) ?? d.oledBlackIntensity
        showPosterTitle = try c.decodeIfPresent(Bool.self, forKey: .showPosterTitle) ?? d.showPosterTitle
        subtitleFontChoice = try c.decodeIfPresent(FontChoice.self, forKey: .subtitleFontChoice) ?? d.subtitleFontChoice
        debridProvider = try c.decodeIfPresent(DebridProvider.self, forKey: .debridProvider) ?? d.debridProvider
        debridAutoResolve = try c.decodeIfPresent(Bool.self, forKey: .debridAutoResolve) ?? d.debridAutoResolve
        showRatingBadge = try c.decodeIfPresent(Bool.self, forKey: .showRatingBadge) ?? d.showRatingBadge
        showYearBadge = try c.decodeIfPresent(Bool.self, forKey: .showYearBadge) ?? d.showYearBadge
        showQualityBadge = try c.decodeIfPresent(Bool.self, forKey: .showQualityBadge) ?? d.showQualityBadge
        showDurationBadge = try c.decodeIfPresent(Bool.self, forKey: .showDurationBadge) ?? d.showDurationBadge
        showHeroBanner = try c.decodeIfPresent(Bool.self, forKey: .showHeroBanner) ?? d.showHeroBanner
        homeRows = try c.decodeIfPresent([HomeRowConfig].self, forKey: .homeRows) ?? d.homeRows
        detailLayout = try c.decodeIfPresent(DetailLayout.self, forKey: .detailLayout) ?? d.detailLayout
        hideSpoilers = try c.decodeIfPresent(Bool.self, forKey: .hideSpoilers) ?? d.hideSpoilers
        subtitleSize = try c.decodeIfPresent(TextSizeChoice.self, forKey: .subtitleSize) ?? d.subtitleSize
        subtitleColorHex = try c.decodeIfPresent(String.self, forKey: .subtitleColorHex) ?? d.subtitleColorHex
        subtitleBackground = try c.decodeIfPresent(Bool.self, forKey: .subtitleBackground) ?? d.subtitleBackground
        subtitlePosition = try c.decodeIfPresent(SubtitlePosition.self, forKey: .subtitlePosition) ?? d.subtitlePosition
        playerPreference = try c.decodeIfPresent(PlayerPreference.self, forKey: .playerPreference) ?? d.playerPreference
        showSkipIntro = try c.decodeIfPresent(Bool.self, forKey: .showSkipIntro) ?? d.showSkipIntro
        showNextEpisode = try c.decodeIfPresent(Bool.self, forKey: .showNextEpisode) ?? d.showNextEpisode
        preferredQuality = try c.decodeIfPresent(QualityPreference.self, forKey: .preferredQuality) ?? d.preferredQuality
        preferredAudioLanguage = try c.decodeIfPresent(String.self, forKey: .preferredAudioLanguage) ?? d.preferredAudioLanguage
        preferredSubtitleLanguage = try c.decodeIfPresent(String.self, forKey: .preferredSubtitleLanguage) ?? d.preferredSubtitleLanguage
        bufferSize = try c.decodeIfPresent(BufferSizeChoice.self, forKey: .bufferSize) ?? d.bufferSize
        audioOutput = try c.decodeIfPresent(AudioOutputPreference.self, forKey: .audioOutput) ?? d.audioOutput
        preferredAudioCodec = try c.decodeIfPresent(AudioCodecPreference.self, forKey: .preferredAudioCodec) ?? d.preferredAudioCodec
        subtitleFormat = try c.decodeIfPresent(SubtitleFormatPreference.self, forKey: .subtitleFormat) ?? d.subtitleFormat
        matchContentEnabled = try c.decodeIfPresent(Bool.self, forKey: .matchContentEnabled) ?? d.matchContentEnabled
        panelPresentsDolbyVision = try c.decodeIfPresent(Bool.self, forKey: .panelPresentsDolbyVision) ?? d.panelPresentsDolbyVision
        dialogueBoost = try c.decodeIfPresent(Bool.self, forKey: .dialogueBoost) ?? d.dialogueBoost
        loudnessNormalization = try c.decodeIfPresent(Bool.self, forKey: .loudnessNormalization) ?? d.loudnessNormalization
        activeProvider = try c.decodeIfPresent(AccountProvider.self, forKey: .activeProvider) ?? d.activeProvider
        traktSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .traktSyncEnabled) ?? d.traktSyncEnabled
        traktScrobbleEnabled = try c.decodeIfPresent(Bool.self, forKey: .traktScrobbleEnabled) ?? d.traktScrobbleEnabled
        traktPullEnabled = try c.decodeIfPresent(Bool.self, forKey: .traktPullEnabled) ?? d.traktPullEnabled
        traktPushWatchedEnabled = try c.decodeIfPresent(Bool.self, forKey: .traktPushWatchedEnabled) ?? d.traktPushWatchedEnabled
        tmdbSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .tmdbSyncEnabled) ?? d.tmdbSyncEnabled
        traktWatchlistEnabled = try c.decodeIfPresent(Bool.self, forKey: .traktWatchlistEnabled) ?? d.traktWatchlistEnabled
        streamSortOrder = try c.decodeIfPresent(StreamSortOrder.self, forKey: .streamSortOrder) ?? d.streamSortOrder
        preferRemuxStreams = try c.decodeIfPresent(Bool.self, forKey: .preferRemuxStreams) ?? d.preferRemuxStreams
        preferDolbyVision = try c.decodeIfPresent(Bool.self, forKey: .preferDolbyVision) ?? d.preferDolbyVision
        maxStreamSizeGB = try c.decodeIfPresent(Double.self, forKey: .maxStreamSizeGB) ?? d.maxStreamSizeGB
        subtitleOffsetMs = try c.decodeIfPresent(Int.self, forKey: .subtitleOffsetMs) ?? d.subtitleOffsetMs
        audioOffsetMs = try c.decodeIfPresent(Int.self, forKey: .audioOffsetMs) ?? d.audioOffsetMs
        showPlaybackStats = try c.decodeIfPresent(Bool.self, forKey: .showPlaybackStats) ?? d.showPlaybackStats
        defaultPlaybackSpeed = try c.decodeIfPresent(Double.self, forKey: .defaultPlaybackSpeed) ?? d.defaultPlaybackSpeed
        episodeNotificationsEnabled = try c.decodeIfPresent(Bool.self, forKey: .episodeNotificationsEnabled) ?? d.episodeNotificationsEnabled
        kidsMaxCertification = try c.decodeIfPresent(KidsMaxCertification.self, forKey: .kidsMaxCertification) ?? d.kidsMaxCertification
        showIMDbRating = try c.decodeIfPresent(Bool.self, forKey: .showIMDbRating) ?? d.showIMDbRating
        showTraktRating = try c.decodeIfPresent(Bool.self, forKey: .showTraktRating) ?? d.showTraktRating
        showTMDBRating = try c.decodeIfPresent(Bool.self, forKey: .showTMDBRating) ?? d.showTMDBRating
        showRottenTomatoesRating = try c.decodeIfPresent(Bool.self, forKey: .showRottenTomatoesRating) ?? d.showRottenTomatoesRating
        showMetacriticRating = try c.decodeIfPresent(Bool.self, forKey: .showMetacriticRating) ?? d.showMetacriticRating
        trailerAutoplayOnFocus = try c.decodeIfPresent(Bool.self, forKey: .trailerAutoplayOnFocus) ?? d.trailerAutoplayOnFocus
        showClock = try c.decodeIfPresent(Bool.self, forKey: .showClock) ?? d.showClock
        clockPosition = try c.decodeIfPresent(ClockPosition.self, forKey: .clockPosition) ?? d.clockPosition
        posterFocusPreviewEnabled = try c.decodeIfPresent(Bool.self, forKey: .posterFocusPreviewEnabled) ?? d.posterFocusPreviewEnabled
        // Trailer preview delay migration: older saves only had the
        // two legacy bools — either switched off means .off,
        // otherwise the new default (3 s).
        trailerPreviewDelay = try c.decodeIfPresent(
            TrailerPreviewDelay.self, forKey: .trailerPreviewDelay)
            ?? ((trailerAutoplayOnFocus && posterFocusPreviewEnabled)
                ? d.trailerPreviewDelay : .off)
        showSmartTopRatedRow = try c.decodeIfPresent(Bool.self, forKey: .showSmartTopRatedRow) ?? d.showSmartTopRatedRow
        showSmartUnwatchedRow = try c.decodeIfPresent(Bool.self, forKey: .showSmartUnwatchedRow) ?? d.showSmartUnwatchedRow
        showSmartNewThisWeekRow = try c.decodeIfPresent(Bool.self, forKey: .showSmartNewThisWeekRow) ?? d.showSmartNewThisWeekRow
        screensaverMinutes = try c.decodeIfPresent(Int.self, forKey: .screensaverMinutes) ?? d.screensaverMinutes
        autoThemeEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoThemeEnabled) ?? d.autoThemeEnabled
        dayTheme = try c.decodeIfPresent(AppTheme.self, forKey: .dayTheme) ?? d.dayTheme
        eveningTheme = try c.decodeIfPresent(AppTheme.self, forKey: .eveningTheme) ?? d.eveningTheme
        dayThemeStartHour = try c.decodeIfPresent(Int.self, forKey: .dayThemeStartHour) ?? d.dayThemeStartHour
        eveningThemeStartHour = try c.decodeIfPresent(Int.self, forKey: .eveningThemeStartHour) ?? d.eveningThemeStartHour
        cinemaModeEnabled = try c.decodeIfPresent(Bool.self, forKey: .cinemaModeEnabled) ?? d.cinemaModeEnabled
        smartSkipEnabled = try c.decodeIfPresent(Bool.self, forKey: .smartSkipEnabled) ?? d.smartSkipEnabled
        smartSkipAutoApply = try c.decodeIfPresent(Bool.self, forKey: .smartSkipAutoApply) ?? d.smartSkipAutoApply
        // Per-segment skip migration: older saves only had
        // showSkipIntro + smartSkipAutoApply.
        skipIntroEnabled = try c.decodeIfPresent(Bool.self, forKey: .skipIntroEnabled) ?? showSkipIntro
        skipRecapEnabled = try c.decodeIfPresent(Bool.self, forKey: .skipRecapEnabled) ?? d.skipRecapEnabled
        skipOutroEnabled = try c.decodeIfPresent(Bool.self, forKey: .skipOutroEnabled) ?? d.skipOutroEnabled
        let legacyMode: SkipSegmentMode = smartSkipAutoApply ? .automatic : .manual
        skipIntroMode = try c.decodeIfPresent(SkipSegmentMode.self, forKey: .skipIntroMode) ?? legacyMode
        skipRecapMode = try c.decodeIfPresent(SkipSegmentMode.self, forKey: .skipRecapMode) ?? legacyMode
        skipOutroMode = try c.decodeIfPresent(SkipSegmentMode.self, forKey: .skipOutroMode) ?? legacyMode
        autoMinQualityRank = try c.decodeIfPresent(Int.self, forKey: .autoMinQualityRank) ?? d.autoMinQualityRank
        autoMaxQualityRank = try c.decodeIfPresent(Int.self, forKey: .autoMaxQualityRank) ?? d.autoMaxQualityRank
        autoOnly4KRemux = try c.decodeIfPresent(Bool.self, forKey: .autoOnly4KRemux) ?? d.autoOnly4KRemux
        autoExcludeLowQuality = try c.decodeIfPresent(Bool.self, forKey: .autoExcludeLowQuality) ?? d.autoExcludeLowQuality
        autoPreferredHDR = try c.decodeIfPresent(AutoHDRPreference.self, forKey: .autoPreferredHDR) ?? d.autoPreferredHDR
    }
}

// MARK: - Profile avatars (20 built-in cinematic scenes)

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
    /// Exactly 20 striking cinematic scene avatars, in Rakan's
    /// requested order: sky castle, desert sun, storm wave, volcano,
    /// aurora, moon castle, canyon train, speed race, cinema palace,
    /// storm ship, space station, jungle temple, bamboo gate, dawn
    /// balloons, lighthouse, golden field, ocean depths, neon
    /// motorcycle, western town, mythic library. The actual scene
    /// images live in `ProfileAvatarImages.base64ByID`, keyed by id.
    static let all: [ProfileAvatar] = [
        ProfileAvatar(id: "neonCity", nameArabic: "قلعة السحاب", nameEnglish: "Sky Castle",
                      symbol: "cloud.sun.fill",
                      gradientStartHex: "#431407", gradientEndHex: "#FB923C"),
        ProfileAvatar(id: "desertSun", nameArabic: "شمس الصحراء", nameEnglish: "Desert Sun",
                      symbol: "sun.max.fill",
                      gradientStartHex: "#7C2D12", gradientEndHex: "#F59E0B"),
        ProfileAvatar(id: "stormWave", nameArabic: "موجة العاصفة", nameEnglish: "Storm Wave",
                      symbol: "water.waves",
                      gradientStartHex: "#082F49", gradientEndHex: "#22D3EE"),
        ProfileAvatar(id: "volcano", nameArabic: "البركان", nameEnglish: "Volcano",
                      symbol: "flame.fill",
                      gradientStartHex: "#1C0A00", gradientEndHex: "#F97316"),
        ProfileAvatar(id: "aurora", nameArabic: "الشفق القطبي", nameEnglish: "Aurora",
                      symbol: "moon.stars.fill",
                      gradientStartHex: "#022C22", gradientEndHex: "#34D399"),
        ProfileAvatar(id: "moonCastle", nameArabic: "قلعة القمر", nameEnglish: "Moon Castle",
                      symbol: "moon.fill",
                      gradientStartHex: "#111827", gradientEndHex: "#93C5FD"),
        ProfileAvatar(id: "canyonTrain", nameArabic: "قطار الوادي", nameEnglish: "Canyon Train",
                      symbol: "tram.fill",
                      gradientStartHex: "#451A03", gradientEndHex: "#FB923C"),
        ProfileAvatar(id: "speedRace", nameArabic: "سباق السرعة", nameEnglish: "Speed Race",
                      symbol: "flag.fill",
                      gradientStartHex: "#450A0A", gradientEndHex: "#EF4444"),
        ProfileAvatar(id: "boxingRing", nameArabic: "قصر السينما", nameEnglish: "Cinema Palace",
                      symbol: "ticket.fill",
                      gradientStartHex: "#450A0A", gradientEndHex: "#F59E0B"),
        ProfileAvatar(id: "stormShip", nameArabic: "سفينة العاصفة", nameEnglish: "Storm Ship",
                      symbol: "sailboat.fill",
                      gradientStartHex: "#111827", gradientEndHex: "#38BDF8"),
        ProfileAvatar(id: "spaceStation", nameArabic: "محطة الفضاء", nameEnglish: "Space Station",
                      symbol: "globe.americas.fill",
                      gradientStartHex: "#020617", gradientEndHex: "#F59E0B"),
        ProfileAvatar(id: "jungleTemple", nameArabic: "معبد الغابة", nameEnglish: "Jungle Temple",
                      symbol: "leaf.fill",
                      gradientStartHex: "#052E16", gradientEndHex: "#4ADE80"),
        ProfileAvatar(id: "tokyoAlley", nameArabic: "بوابة الخيزران", nameEnglish: "Bamboo Gate",
                      symbol: "tree.fill",
                      gradientStartHex: "#052E16", gradientEndHex: "#EF4444"),
        ProfileAvatar(id: "dawnBalloons", nameArabic: "منطاد الفجر", nameEnglish: "Dawn Balloons",
                      symbol: "cloud.fill",
                      gradientStartHex: "#7C2D12", gradientEndHex: "#FDBA74"),
        ProfileAvatar(id: "lighthouse", nameArabic: "المنارة", nameEnglish: "Lighthouse",
                      symbol: "flashlight.on.fill",
                      gradientStartHex: "#0F172A", gradientEndHex: "#E2E8F0"),
        ProfileAvatar(id: "goldenField", nameArabic: "حقل الذهب", nameEnglish: "Golden Field",
                      symbol: "sun.horizon.fill",
                      gradientStartHex: "#713F12", gradientEndHex: "#FACC15"),
        ProfileAvatar(id: "oceanDepths", nameArabic: "أعماق المحيط", nameEnglish: "Ocean Depths",
                      symbol: "fish.fill",
                      gradientStartHex: "#082F49", gradientEndHex: "#2DD4BF"),
        ProfileAvatar(id: "neonMotorcycle", nameArabic: "دراجة النيون", nameEnglish: "Neon Motorcycle",
                      symbol: "motorcycle.fill",
                      gradientStartHex: "#1E1B4B", gradientEndHex: "#22D3EE"),
        ProfileAvatar(id: "westernTown", nameArabic: "بلدة الغرب", nameEnglish: "Western Town",
                      symbol: "house.fill",
                      gradientStartHex: "#431407", gradientEndHex: "#FB7185"),
        ProfileAvatar(id: "crystalCave", nameArabic: "مكتبة الأساطير", nameEnglish: "Mythic Library",
                      symbol: "books.vertical.fill",
                      gradientStartHex: "#2A1203", gradientEndHex: "#FBBF24")
    ]

    /// Earlier avatar sets, kept only so saved profiles migrate by
    /// index to the scene set instead of breaking or collapsing onto
    /// the default avatar. First list: the cancelled character set;
    /// second: the original icon set.
    static let legacyIDListsInOrder: [[String]] = [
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
            if let index = legacyIDs.firstIndex(of: stored),
               index < all.count {
                return all[index]
            }
        }
        return all[0]
    }

    static func avatar(id: String) -> ProfileAvatar {
        migratedAvatar(id: id)
    }

    /// First avatar not already used by another profile (auto-assign for
    /// new profiles); wraps to the start when all 20 are taken.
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
        recapEndSeconds = try c.decodeIfPresent(Double.self, forKey: .recapEndSeconds)
        introEndSeconds = try c.decodeIfPresent(Double.self, forKey: .introEndSeconds)
        outroStartBeforeEndSeconds = try c.decodeIfPresent(
            Double.self, forKey: .outroStartBeforeEndSeconds)
        samples = try c.decodeIfPresent(Int.self, forKey: .samples) ?? 0
        recapSamples = try c.decodeIfPresent(Int.self, forKey: .recapSamples) ?? 0
        introSamples = try c.decodeIfPresent(Int.self, forKey: .introSamples) ?? samples
        outroSamples = try c.decodeIfPresent(Int.self, forKey: .outroSamples) ?? 0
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
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "ملف"
        avatarSymbol = try c.decodeIfPresent(String.self, forKey: .avatarSymbol)
            ?? "person.crop.circle.fill"
        if let stored = try c.decodeIfPresent(String.self, forKey: .avatarID),
           ProfileAvatars.all.contains(where: { $0.id == stored })
            || ProfileAvatars.legacyIDsInOrder.contains(stored) {
            avatarID = ProfileAvatars.migratedAvatar(id: stored).id
        } else if let index = ProfileAvatars.legacySymbolsInOrder
            .firstIndex(of: avatarSymbol), index < ProfileAvatars.all.count {
            avatarID = ProfileAvatars.all[index].id
        } else {
            avatarID = ProfileAvatars.all[0].id
        }
        settings = try c.decodeIfPresent(CustomizationSettings.self, forKey: .settings)
            ?? CustomizationSettings()
        library = try c.decodeIfPresent([MediaCollection.Item].self, forKey: .library) ?? []
        collections = try c.decodeIfPresent([MediaCollection].self, forKey: .collections) ?? []
        watchedVideoIDs = try c.decodeIfPresent([String].self, forKey: .watchedVideoIDs) ?? []
        progress = try c.decodeIfPresent([String: Double].self, forKey: .progress) ?? [:]
        progressUpdatedAt = try c.decodeIfPresent([String: Double].self, forKey: .progressUpdatedAt) ?? [:]
        continueItems = try c.decodeIfPresent([ContinueItem].self, forKey: .continueItems) ?? []
        watchlist = try c.decodeIfPresent([MediaCollection.Item].self, forKey: .watchlist) ?? []
        watchlistSyncedIDs = try c.decodeIfPresent([String].self, forKey: .watchlistSyncedIDs) ?? []
        watchHistory = try c.decodeIfPresent([WatchEvent].self, forKey: .watchHistory) ?? []
        subtitleOffsetsMs = try c.decodeIfPresent([String: Int].self, forKey: .subtitleOffsetsMs) ?? [:]
        audioOffsetsMs = try c.decodeIfPresent([String: Int].self, forKey: .audioOffsetsMs) ?? [:]
        isKidsProfile = try c.decodeIfPresent(Bool.self, forKey: .isKidsProfile) ?? false
        personalRatings = try c.decodeIfPresent([String: Int].self, forKey: .personalRatings) ?? [:]
        if let saved = try c.decodeIfPresent(
            [String: PersonalVerdict].self, forKey: .verdicts) {
            verdicts = saved
        } else {
            // Migrate legacy stars: 4-5 like, 1-2 dislike, 3 neutral.
            verdicts = personalRatings.compactMapValues {
                PersonalVerdict(stars: $0)
            }
        }
        serverMemory = try c.decodeIfPresent([String: ServerMemory].self, forKey: .serverMemory) ?? [:]
        skipMarks = try c.decodeIfPresent([String: SkipMarks].self, forKey: .skipMarks) ?? [:]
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

// MARK: - Theme palette

struct ThemePalette {
    var background: Color
    var surface: Color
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
    /// Fill behind a focused row: surface + slight accent wash,
    /// never a solid accent block (that flipped text colour).
    var focusFillColor: Color

    init(settings: CustomizationSettings) {
        let theme = settings.effectiveTheme()
        self.theme = theme
        accent = Color(hex: settings.accentHex) ?? .orange
        primaryText = .white
        focusTextColor = .white
        focusRingColor = accent
        focusGlowColor = accent.opacity(theme.focusGlowOpacity)
        cardCornerRadius = theme.cardCornerRadius
        focusScale = theme.focusScale
        focusAnimationDuration = theme.focusAnimationDuration
        focusBorderWidth = theme.focusBorderWidth
        switch theme {
        case .dark:
            background = Color(red: 0.05, green: 0.05, blue: 0.08)
            backgroundGradient = [Color(red: 0.07, green: 0.07, blue: 0.11),
                                  Color(red: 0.03, green: 0.03, blue: 0.05)]
            surface = Color.white.opacity(0.08)
            secondaryText = Color.white.opacity(0.68)
        case .oledBlack:
            background = .black
            backgroundGradient = [.black, .black]
            surface = Color.white.opacity(0.06)
            secondaryText = Color.white.opacity(0.70)
        case .glass:
            background = Color(red: 0.10, green: 0.12, blue: 0.18)
            backgroundGradient = [Color(red: 0.16, green: 0.20, blue: 0.34),
                                  Color(red: 0.05, green: 0.06, blue: 0.12)]
            surface = Color.white.opacity(0.16)
            secondaryText = Color.white.opacity(0.74)
        case .cinematic:
            // Evening theme: warmer but brighter than before, with
            // stronger secondary text — the old values made the
            // focus ring and labels nearly invisible (ghost cursor).
            background = Color(red: 0.10, green: 0.06, blue: 0.04)
            backgroundGradient = [Color(red: 0.20, green: 0.10, blue: 0.05),
                                  Color(red: 0.05, green: 0.03, blue: 0.02)]
            surface = Color(red: 0.24, green: 0.15, blue: 0.10)
            secondaryText = Color.white.opacity(0.80)
        }
        // Glass/cinematic surfaces carry a hint of the accent via
        // focusFillColor and gradients; the base surface stays a
        // readable neutral so text contrast never depends on accent.
        focusFillColor = accent.opacity(0.18)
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
