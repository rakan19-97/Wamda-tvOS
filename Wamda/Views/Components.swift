import SwiftUI
import UIKit

// MARK: - Typography (text-size percent + chosen font, app-wide)
//
// Single helper every view in Root/Home/Browse/Components uses so
// the 30-200% text-size setting and the chosen tvOS font actually
// apply (previously only a few labels multiplied the legacy
// three-step `textSize.scale`, and `.system(design:)` never
// applied the named font at all). `display` caps the scale for
// huge hero/banner titles so 200% cannot push the synopsis and
// actions off screen; body text uses the full percent.
enum WamdaTypography {
    static func font(_ settings: CustomizationSettings,
                     size: CGFloat,
                     weight: Font.Weight = .regular) -> Font {
        settings.fontChoice.font(
            size: size * settings.textScale, weight: weight)
    }

    static func displayFont(_ settings: CustomizationSettings,
                            size: CGFloat,
                            weight: Font.Weight = .bold) -> Font {
        let scale = min(max(settings.textScale, 0.7), 1.35)
        return settings.fontChoice.font(
            size: size * scale, weight: weight)
    }
}

/// tvOS layout metrics (proportions overhaul): one source of
/// truth for Browse/Components so every screen shares the same
/// margins, poster geometry, spacing, and type floors instead
/// of per-view magic numbers drifting apart. Content sits
/// 90pt from each side (plus any overlay-sidebar clearance the
/// caller adds) and 60pt top/bottom; the standard portrait
/// poster is 260x390 and the focused landscape morph widens
/// at that same height. Body text never goes below 27,
/// captions never below 23, chips/buttons are at least 56 tall.
enum WamdaMetrics {
    static let sideMargin: CGFloat = 90
    static let verticalMargin: CGFloat = 60
    static let itemSpacing: CGFloat = 32
    static let rowSpacing: CGFloat = 36
    static let chipMinHeight: CGFloat = 56
    static let rowTitleSize: CGFloat = 38
    static let bodySize: CGFloat = 27
    static let captionSize: CGFloat = 23

    /// Portrait poster width per size setting (standard 260).
    /// Normalised here because PosterSize.width (180/240/320)
    /// made standard rows read small on a 1080p TV.
    static func portraitWidth(
        _ settings: CustomizationSettings) -> CGFloat {
        switch settings.posterSize {
        case .compact: return 220
        case .standard: return 260
        case .large: return 300
        }
    }

    /// Card width in rows AND grids (one geometry everywhere).
    /// Landscape shape keeps the old 1.5x width so a landscape
    /// row still shows several titles; only the focus morph
    /// widens at full portrait height.
    static func posterWidth(
        _ settings: CustomizationSettings) -> CGFloat {
        let portrait = portraitWidth(settings)
        return settings.posterShape == .landscape
            ? portrait * 1.5 : portrait
    }

    static func posterHeight(
        _ settings: CustomizationSettings) -> CGFloat {
        posterWidth(settings) / settings.posterShape.aspectRatio
    }
}

// MARK: - Frosted glass (one transparent material app-wide)
//
// The top-bar pill recipe, shared by every card / popup / option
// surface so they all read as the same transparent frosted glass
// instead of opaque black/surface fills: ultraThinMaterial at
// 0.72, a white gradient edge (0.45 -> 0.14), soft drop shadow.
// `tint` layers a translucent colour wash (selected option);
// `strokeColor` replaces the gradient edge (selected ring).
struct FrostedGlassBackground: View {
    var cornerRadius: CGFloat = 24
    var opacity: Double = 0.72
    var tint: Color? = nil
    var strokeColor: Color? = nil
    var strokeWidth: CGFloat = 1.5

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius,
                         style: .continuous)
            .fill(.ultraThinMaterial.opacity(opacity))
            .overlay {
                if let tint {
                    RoundedRectangle(cornerRadius: cornerRadius,
                                     style: .continuous)
                        .fill(tint)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius,
                                 style: .continuous)
                    .stroke(strokeStyle, lineWidth: strokeWidth))
            .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
    }

    private var strokeStyle: AnyShapeStyle {
        if let strokeColor {
            return AnyShapeStyle(strokeColor)
        }
        return AnyShapeStyle(LinearGradient(
            colors: [Color.white.opacity(0.45),
                     Color.white.opacity(0.14)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing))
    }
}

extension View {
    /// Transparent frosted-glass card background (top-bar style).
    func frostedGlass(cornerRadius: CGFloat = 24,
                      opacity: Double = 0.72,
                      tint: Color? = nil,
                      strokeColor: Color? = nil,
                      strokeWidth: CGFloat = 1.5) -> some View {
        background(FrostedGlassBackground(
            cornerRadius: cornerRadius, opacity: opacity,
            tint: tint, strokeColor: strokeColor,
            strokeWidth: strokeWidth))
    }
}

/// Width of the overlay sidebar when it floats over a full-bleed
/// banner section (Home/Discover): banner artwork ignores it,
/// row titles / poster rows / hero text inset by it so nothing
/// hides under the sidebar. Zero in every other layout/section
/// (RootView pads those sections itself).
private struct LeadingChromeInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var wamdaLeadingChromeInset: CGFloat {
        get { self[LeadingChromeInsetKey.self] }
        set { self[LeadingChromeInsetKey.self] = newValue }
    }
}

extension Notification.Name {
    /// Banner "move up" asks RootView to focus the chrome item
    /// for the current section (the banner intercepts all move
    /// commands for left/right title switching, so up/down are
    /// handed off explicitly instead of trapping the user).
    static let wamdaFocusChrome =
        Notification.Name("wamda.focusChrome")
}

/// Built-in profile avatar: one of Rakan's embedded images
/// (`ProfileAvatarImages`), fill-cropped CIRCULAR everywhere it
/// shows (picker, profile header, top bar) with a subtle border
/// and glow. Falls back to a gradient + SF Symbol if the embedded
/// image ever fails to decode.
struct ProfileAvatarView: View {
    let avatar: ProfileAvatar
    var size: CGFloat = 84

    var body: some View {
        Group {
            if let image = ProfileAvatarImages.image(for: avatar.id) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [Color(hex: avatar.gradientStartHex) ?? .gray,
                                 Color(hex: avatar.gradientEndHex) ?? .black],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: avatar.symbol)
                        .font(.system(size: size * 0.44, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            Circle()
                .stroke(Color.white.opacity(0.28),
                        lineWidth: max(1.5, size * 0.022)))
        .shadow(color: (Color(hex: avatar.gradientEndHex) ?? .black)
                    .opacity(0.45),
                radius: size * 0.12, y: size * 0.04)
        .accessibilityLabel(avatar.nameArabic)
    }
}

// MARK: - Focus (single-colour cursor, no auto-zoom jumps)
//
// tvOS `.buttonStyle(.card)` scales the whole card AND adds its own
// shadow/highlight; combined with our poster shadow/border that read
// as a double cursor with a zoom jump. Every focusable card/button in
// Home/Discover now uses this one style instead: a subtle, consistent
// 1.05 scale plus ONE accent ring. Nothing else changes colour.

struct WamdaFocusButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 22
    var scale: CGFloat = 1.05
    /// Ring drawn this far inside the label bounds. Full-bleed
    /// banners pass a few points so the ring is not clipped by
    /// the screen edge.
    var ringInset: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        FocusButtonBody(configuration: configuration,
                        cornerRadius: cornerRadius, scale: scale,
                        ringInset: ringInset)
    }

    private struct FocusButtonBody: View {
        @EnvironmentObject private var store: AppStore
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration
        let cornerRadius: CGFloat
        let scale: CGFloat
        let ringInset: CGFloat

        /// Focused element is visibly larger than its neighbours
        /// (item 21): at least the theme's focus scale, never the
        /// old big white highlight box. `scale == 1` opts out
        /// (full-screen banner, where scaling would crop art).
        private var focusedScale: CGFloat {
            guard scale > 1 else { return 1 }
            return min(max(scale, store.palette.focusScale, 1.04), 1.08)
        }

        var body: some View {
            configuration.label
                .focusEffectDisabled()
                .overlay(
                    RoundedRectangle(
                        cornerRadius: max(cornerRadius - ringInset, 0),
                        style: .continuous)
                        .stroke(store.palette.focusRingColor,
                                lineWidth: isFocused
                                    ? store.palette.focusBorderWidth
                                    : 0)
                        .padding(ringInset))
                .shadow(color: isFocused
                        ? store.palette.focusGlowColor.opacity(0.35)
                        : .clear,
                        radius: 18, y: 6)
                .scaleEffect(configuration.isPressed
                             ? 0.98 : (isFocused ? focusedScale : 1))
                .animation(.easeOut(
                    duration: store.palette.focusAnimationDuration),
                    value: isFocused)
                .animation(.easeOut(duration: 0.12),
                           value: configuration.isPressed)
        }
    }
}

/// Theme-character background (item 10): each theme gets its own
/// treatment, not just a palette swap — OLED is true black with
/// no wash, Glass layers translucent light over a diagonal
/// gradient, Cinematic is a warm evening vignette, Dark is a
/// quiet navy gradient. The accent never tints the background;
/// it is reserved for the focus cursor.
struct ThemedBackgroundView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        ZStack {
            LinearGradient(
                colors: store.palette.backgroundGradient,
                startPoint: .topLeading, endPoint: .bottomTrailing)
            switch store.palette.theme {
            case .oledBlack:
                Color.black
            case .glass:
                RadialGradient(
                    colors: [Color.white.opacity(0.14), .clear],
                    center: .topLeading,
                    startRadius: 40, endRadius: 1100)
                LinearGradient(
                    colors: [Color.white.opacity(0.06), .clear,
                             Color.black.opacity(0.35)],
                    startPoint: .top, endPoint: .bottom)
            case .cinematic:
                RadialGradient(
                    colors: [Color(red: 0.35, green: 0.18,
                                   blue: 0.06).opacity(0.55),
                             .clear],
                    center: .top, startRadius: 60, endRadius: 1250)
                LinearGradient(
                    colors: [.clear, Color.black.opacity(0.55)],
                    startPoint: .center, endPoint: .bottom)
            case .dark:
                RadialGradient(
                    colors: [Color.white.opacity(0.05), .clear],
                    center: .topTrailing,
                    startRadius: 60, endRadius: 1150)
                LinearGradient(
                    colors: [.clear, Color.black.opacity(0.45)],
                    startPoint: .center, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
    }
}

/// Poster/backdrop image with a branded placeholder while loading or
/// on failure. Artwork quality setting rewrites CDN size segments
/// (up to original/4K); decoding is downsampled to display size and
/// cached (see Artwork.swift) so 4K artwork stays memory-safe.
///
/// Perf notes (Discover freeze fix): NO GeometryReader per poster
/// (hundreds of them in rows made layout + task restarts churn on
/// every scroll/focus pass) — callers pass `maxPixelSize` for their
/// tile instead. A synchronous cache hit renders immediately, the
/// load task only re-runs when the URL/quality/size bucket changes,
/// and download + decode happen off the main actor.
///
/// Fallback chain: if the primary URL is missing or fails to load,
/// `fallbackURLString` is tried next (episode still -> backdrop ->
/// poster); if that also fails, a dark gradient + title placeholder
/// shows — never a blank/white tile.
struct PosterImage: View {
    @EnvironmentObject private var store: AppStore
    let urlString: String?
    var title: String = ""
    var kind: ArtworkKind = .poster
    /// Second-chance artwork when the primary is nil/broken.
    var fallbackURLString: String? = nil
    /// Detail page forces max quality regardless of poster setting.
    var qualityOverride: PosterQuality? = nil
    /// Decode cap (longest side, px). Callers pass ~2x tile size;
    /// full-screen backdrops pass 3840.
    var maxPixelSize: CGFloat = 900
    /// False for an overlay layer crossfading over artwork that is
    /// already on screen (focused-poster morph): the opaque
    /// placeholder must not cover the poster underneath while the
    /// backdrop loads, and total failure just leaves the poster.
    var showsPlaceholder: Bool = true
    /// False holds the load (morph backdrop layer stays mounted
    /// for a smooth width animation but must not download until
    /// its card is focused). Flipping back to false keeps any
    /// already-loaded image for the fade-out / next focus.
    var loadsArtwork: Bool = true

    @State private var image: UIImage?
    /// Task key the current `image` belongs to, so a recycled cell
    /// never shows the previous title's artwork.
    @State private var loadedKey: String?

    private var quality: PosterQuality {
        qualityOverride ?? store.settings.posterQuality
    }

    /// Upgraded candidate URLs, primary first, de-duplicated.
    private var candidates: [String] {
        var seen = Set<String>()
        return [urlString, fallbackURLString]
            .compactMap { ArtworkURL.upgraded($0, quality: quality,
                                              kind: kind) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private var taskKey: String {
        // Coarse bucket (200px steps): near-identical tile sizes
        // share one load/decode.
        candidates.joined(separator: "|")
            + "#\(Int(maxPixelSize / 200))"
    }

    var body: some View {
        ZStack {
            if showsPlaceholder {
                placeholder
            }
            if let image, loadedKey == taskKey {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        // Artwork fades in over the placeholder (or, for the morph
        // overlay, over the poster) instead of popping.
        .animation(.easeInOut(duration: 0.25), value: loadedKey)
        // loadsArtwork is part of the task id so flipping it on
        // starts the held load; flipping it off re-runs load(),
        // which returns without touching the loaded image.
        .task(id: taskKey + (loadsArtwork ? "|load" : "|hold")) {
            await load()
        }
        .accessibilityLabel(title)
    }

    @MainActor
    private func load() async {
        guard loadsArtwork else { return }
        let key = taskKey
        let urls = candidates
        guard !urls.isEmpty else {
            image = nil
            loadedKey = nil
            return
        }
        let cap = min(max(maxPixelSize, 200), 3840)
        for url in urls {
            if let cached = ArtworkImageCache.shared.cachedImage(
                urlString: url, maxPixelSize: cap) {
                image = cached
                loadedKey = key
                return
            }
        }
        for url in urls {
            let loaded = await ArtworkImageCache.shared.image(
                urlString: url, maxPixelSize: cap)
            guard !Task.isCancelled else { return }
            if let loaded {
                // Only publish if this cell still wants the same art.
                if taskKey == key {
                    image = loaded
                    loadedKey = key
                }
                return
            }
        }
        if taskKey == key {
            image = nil
            loadedKey = nil
        }
    }

    /// Dark gradient + title. Shown while loading and when every
    /// candidate failed — never blank white, no sparkle glyphs.
    private var placeholder: some View {
        ZStack {
            LinearGradient(
                colors: [store.palette.surface,
                         store.palette.background,
                         Color.black],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: 12) {
                Image(systemName: "film")
                    .font(.system(size: 40))
                    .foregroundColor(store.palette.secondaryText.opacity(0.8))
                if !title.isEmpty {
                    Text(title)
                        .font(WamdaTypography.font(
                            store.settings, size: WamdaMetrics.captionSize))
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                        .foregroundColor(store.palette.secondaryText)
                        .padding(.horizontal, 10)
                }
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One poster card honoring poster shape/size and badge settings.
///
/// Clean posters by default: NO title under the poster and NO
/// year/duration badges (`showPosterTitle` / `showYearBadge` /
/// `showDurationBadge` all default false in Settings.swift; existing
/// installs that saved them on can switch them off in Layout).
///
/// Focused-poster morph (`morphsOnFocus`, set by PosterRow only —
/// grids keep fixed cells): a focused portrait card widens into a
/// landscape tile while its HEIGHT stays put, so the row height,
/// title position, and vertical focus geometry never move; only
/// the width animates and the stack shifts the right-hand
/// neighbours along. The backdrop crossfades in over the poster
/// (poster stays visible, centre-cropped, while it loads and when
/// there is no backdrop). Identity is untouched — same view, same
/// focus binding — so focus cannot be lost to the morph. No morph
/// under Reduce Motion or when the shape setting is already
/// landscape.
struct PosterCard: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let meta: MetaPreview
    /// True in poster rows: widen to landscape while focused.
    var morphsOnFocus: Bool = false

    private var showPosterTitle: Bool {
        store.settings.showPosterTitle
    }

    private var baseWidth: CGFloat {
        WamdaMetrics.posterWidth(store.settings)
    }
    private var height: CGFloat {
        WamdaMetrics.posterHeight(store.settings)
    }
    /// Focused landscape width: 2.4x the portrait width at the
    /// same height (~1.6 aspect, backdrop lightly side-cropped).
    /// A full 16:9 would be 2.67x and shove neighbours/scroll
    /// further for little gain.
    private var expandedWidth: CGFloat { baseWidth * 2.4 }
    private var isExpanded: Bool {
        morphsOnFocus && isFocused && !reduceMotion
            && store.settings.posterShape == .portrait
    }
    private var currentWidth: CGFloat {
        isExpanded ? expandedWidth : baseWidth
    }
    /// Decode cap is CONSTANT across the morph: deriving it from
    /// the animating width would change PosterImage's task key
    /// mid-animation, restart the load, and blank the artwork.
    private var artworkMaxPixelSize: CGFloat {
        max(morphsOnFocus ? expandedWidth : baseWidth, height) * 2
    }
    /// Per-theme card treatment: Glass cards get a brighter
    /// glass edge and soft lift, OLED cards stay flat on true
    /// black, Cinematic cards sit in a deeper warm shadow.
    private var cardBorderOpacity: Double {
        switch store.palette.theme {
        case .glass: return 0.22
        case .oledBlack: return 0.06
        case .cinematic: return 0.12
        case .dark: return 0.10
        }
    }
    private var cardShadowOpacity: Double {
        switch store.palette.theme {
        case .glass: return 0.35
        case .oledBlack: return 0.25
        case .cinematic: return 0.60
        case .dark: return 0.45
        }
    }
    private var cardShadowRadius: CGFloat {
        switch store.palette.theme {
        case .glass: return 22
        case .oledBlack: return 8
        case .cinematic: return 18
        case .dark: return 16
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .topLeading) {
                // Poster layer: always mounted, so the morph has
                // artwork at every width and unfocusing never
                // flashes a placeholder.
                PosterImage(
                    urlString: store.settings.posterShape == .landscape
                        ? (meta.background ?? meta.poster)
                        : meta.poster,
                    title: meta.name,
                    fallbackURLString: store.settings.posterShape
                        == .landscape ? meta.poster : meta.background,
                    maxPixelSize: artworkMaxPixelSize
                )
                .frame(width: currentWidth, height: height)

                // Backdrop layer: stays mounted (so its frame
                // animates with the card instead of snapping to
                // full width on insertion) but only LOADS while
                // expanded — rows don't pay backdrop downloads for
                // unfocused cards. Fades in over the cropped
                // poster, back out as the card narrows. No
                // backdrop in the metadata = the cropped poster
                // is the expanded artwork.
                if morphsOnFocus, meta.background != nil,
                   store.settings.posterShape == .portrait {
                    PosterImage(
                        urlString: meta.background,
                        kind: .backdrop,
                        fallbackURLString: meta.poster,
                        maxPixelSize: artworkMaxPixelSize,
                        showsPlaceholder: false,
                        loadsArtwork: isExpanded
                    )
                    .frame(width: currentWidth, height: height)
                    .opacity(isExpanded ? 1 : 0)
                    .accessibilityHidden(true)
                }
            }
            .frame(width: currentWidth, height: height)
            .clipShape(RoundedRectangle(
                cornerRadius: store.palette.cardCornerRadius,
                style: .continuous))
            // Focus shine: a soft light sheen sweeps across
            // the focused poster (see PosterShineSweep). Width
            // tracks the morph so the sweep stays clipped to the
            // card at every intermediate size.
            .overlay {
                if isFocused && !reduceMotion {
                    PosterShineSweep(width: currentWidth,
                                     height: height,
                                     cornerRadius: store.palette.cardCornerRadius)
                }
            }
            .overlay(
                RoundedRectangle(
                    cornerRadius: store.palette.cardCornerRadius,
                    style: .continuous)
                    .stroke(Color.white.opacity(cardBorderOpacity),
                            lineWidth: 1))
            .overlay(alignment: .topLeading) {
                badges
                    .padding(10)
            }
            .shadow(color: .black.opacity(cardShadowOpacity),
                    radius: cardShadowRadius, y: 8)
            if showPosterTitle {
                // Complete titles: wrap to two lines, never clip a
                // word in half; fixed two-line height keeps rows even.
                Text(meta.name)
                    .font(WamdaTypography.font(
                        store.settings, size: WamdaMetrics.bodySize, weight: .semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .foregroundColor(store.palette.primaryText)
                    // Title keeps the portrait width during the
                    // morph: animating it would re-wrap the text
                    // every frame.
                    .frame(width: baseWidth,
                           height: 76 * min(store.settings.textScale, 1.6),
                           alignment: .topLeading)
            }
        }
        // The morph: width (and the backdrop fade) animate on
        // focus change; the stack re-layouts each frame, so
        // neighbours glide instead of jumping. Moving focus to
        // the next card shrinks this one and widens that one in
        // the same 0.32 s, keeping total row width ~constant.
        .animation(.easeInOut(duration: 0.32), value: isExpanded)
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
        .accessibilityLabel(meta.name)
        // Report this poster's global frame so the قائمتي
        // add/remove animation can start from the actual card.
        // ONLY while focused: a GeometryReader on every poster
        // in every row churned layout on fast remote movement
        // and froze scrolling (item 17). The fly animation
        // always starts from the focused poster (long-press)
        // or the detail/hero artwork, which report separately.
        .background {
            if isFocused {
                PosterFrameReporter(metaID: meta.id)
            }
        }
        // Long-press / menu on any poster: قائمتي add/remove.
        .contextMenu {
            Button {
                store.toggleMyList(MediaCollection.Item(
                    metaID: meta.id, type: meta.type, name: meta.name,
                    poster: meta.poster, year: meta.year?.value,
                    rating: meta.imdbRating?.value))
            } label: {
                Label(
                    store.isInMyList(metaID: meta.id)
                        ? store.tr("إزالة من قائمتي",
                                   "Remove from My List")
                        : store.tr("أضف لقائمتي", "Add to My List"),
                    systemImage: store.isInMyList(metaID: meta.id)
                        ? "bookmark.slash" : "bookmark")
            }
        }
    }

    @ViewBuilder
    private var badges: some View {
        HStack(spacing: 8) {
            if store.settings.showYearBadge, let year = meta.displayYear {
                badge(year)
            }
            if store.settings.showDurationBadge, let runtime = meta.runtime {
                badge(runtime)
            }
            // Quality badge: catalog previews rarely carry quality; the
            // setting is honored on the detail page's stream list instead.
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(WamdaTypography.displayFont(
                store.settings, size: WamdaMetrics.captionSize, weight: .semibold))
            .foregroundColor(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 16)
            .frame(minHeight: WamdaMetrics.chipMinHeight)
            .background(Color.black.opacity(0.65))
            .cornerRadius(12)
    }
}

/// Subtle gloss sweep for the focused poster: a soft diagonal
/// sheen crosses the artwork once when focus lands, then repeats
/// every few seconds while focus rests. Purely decorative —
/// hit-testing off, clipped to the poster shape, and the caller
/// suppresses it entirely under Reduce Motion. Only the focused
/// card mounts it, so rows pay nothing for unfocused posters.
private struct PosterShineSweep: View {
    let width: CGFloat
    let height: CGFloat
    var cornerRadius: CGFloat = 20
    @State private var swept = false

    var body: some View {
        LinearGradient(
            colors: [.clear,
                     Color.white.opacity(0.16),
                     Color.white.opacity(0.05),
                     .clear],
            startPoint: .leading, endPoint: .trailing)
            .frame(width: width * 0.55, height: height * 1.5)
            .rotationEffect(.degrees(18))
            .offset(x: swept ? width * 0.95 : -width * 0.95)
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius,
                                        style: .continuous))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task { await sweepLoop() }
    }

    /// Sweep, rest, repeat while focused; the task is
    /// cancelled when focus leaves (view unmounts).
    @MainActor
    private func sweepLoop() async {
        while !Task.isCancelled {
            swept = false
            withAnimation(.easeInOut(duration: 0.9)) {
                swept = true
            }
            try? await Task.sleep(
                nanoseconds: 4_200_000_000)
        }
    }
}

/// A horizontal scrolling row of posters (one home/catalog row).
struct PosterRow: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.wamdaLeadingChromeInset)
    private var leadingChromeInset
    let title: String
    let items: [MetaPreview]
    /// Optional focus callback (Home poster-focus preview).
    var onFocusItem: ((MetaPreview?) -> Void)? = nil
    /// Optional external focus target on the FIRST poster, so a
    /// banner above the row can hand focus down explicitly
    /// (its move commands are intercepted for title switching).
    var firstItemFocus: FocusState<Bool>.Binding? = nil
    /// Item to refocus when the row reappears (returning from a
    /// detail page restores scroll/focus instead of jumping to
    /// the banner — Rakan 2026-12-22).
    var restoreFocusID: String? = nil
    @FocusState private var focusedID: String?

    init(title: String, items: [MetaPreview],
         onFocusItem: ((MetaPreview?) -> Void)? = nil,
         firstItemFocus: FocusState<Bool>.Binding? = nil,
         restoreFocusID: String? = nil) {
        self.title = title
        // Stable, unique IDs: add-on catalogs sometimes repeat a
        // title; duplicate ForEach IDs cause disappearing cells and
        // focus jumps, so de-duplicate once here (not in body).
        var seen = Set<String>()
        self.items = Array(items.filter {
            seen.insert($0.id).inserted
        }.prefix(60))
        self.onFocusItem = onFocusItem
        self.firstItemFocus = firstItemFocus
        self.restoreFocusID = restoreFocusID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(store.palette.accent)
                    .frame(width: 8, height: 44)
                Text(title)
                    .font(WamdaTypography.font(
                        store.settings, size: WamdaMetrics.rowTitleSize, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                    // Full row titles: wrap to two lines / scale
                    // instead of clipping («TMDB Trending» was cut).
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                if !items.isEmpty {
                    Text("\(items.count)")
                        .font(WamdaTypography.font(
                            store.settings, size: 24,
                            weight: .semibold))
                        .foregroundColor(store.palette.secondaryText)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 18)
                        .frame(minHeight: WamdaMetrics.chipMinHeight)
                        .frostedGlass(cornerRadius: 16)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, WamdaMetrics.sideMargin
                     + leadingChromeInset)
            .padding(.trailing, WamdaMetrics.sideMargin)

            if items.isEmpty {
                Text(store.tr("لا يوجد محتوى بعد", "Nothing here yet"))
                    .font(WamdaTypography.font(
                        store.settings, size: WamdaMetrics.bodySize))
                    .foregroundColor(store.palette.secondaryText)
                    .padding(.leading, WamdaMetrics.sideMargin
                             + leadingChromeInset)
                    .padding(.trailing, WamdaMetrics.sideMargin)
                    .padding(.bottom, 8)
            } else {
                // RTL focus fix: with the whole app in
                // .rightToLeft, SwiftUI mirrors the horizontal
                // ScrollView's content anchoring but tvOS focus
                // geometry does not follow — the row anchored
                // off-screen, focus could move LEFT only and
                // could not come back RIGHT, and the first item
                // was unreachable. Poster rows therefore scroll
                // LTR (first poster at the physical left, Right =
                // next, Left = previous, like every tvOS row);
                // the row title above and the text inside each
                // PosterCard stay in the UI language direction.
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: WamdaMetrics.itemSpacing) {
                        ForEach(items) { meta in
                            if meta.id == items.first?.id,
                               let firstItemFocus {
                                NavigationLink(value: meta) {
                                    PosterCard(meta: meta,
                                               morphsOnFocus: true)
                                }
                                .buttonStyle(WamdaFocusButtonStyle(
                                    cornerRadius: store.palette
                                        .cardCornerRadius))
                                .focused(firstItemFocus)
                            } else {
                                NavigationLink(value: meta) {
                                    PosterCard(meta: meta,
                                               morphsOnFocus: true)
                                }
                                .buttonStyle(WamdaFocusButtonStyle(
                                    cornerRadius: store.palette
                                        .cardCornerRadius))
                                .focused($focusedID, equals: meta.id)
                            }
                        }
                    }
                    // The row scrolls LTR (see below); the overlay
                    // sidebar sits on the UI-leading side, which
                    // is the physical right in Arabic, so the
                    // first poster needs its clearance at the
                    // row's trailing end in RTL and leading end
                    // in LTR.
                    .padding(.leading, WamdaMetrics.sideMargin
                             + (isRTL ? 0 : leadingChromeInset))
                    .padding(.trailing, WamdaMetrics.sideMargin
                             + (isRTL ? leadingChromeInset : 0))
                    // Room for the focus ring + subtle scale so the
                    // focused poster is never clipped by the row.
                    .padding(.vertical, 16)
                }
                .environment(\.layoutDirection, .leftToRight)
                .frame(maxWidth: .infinity)
                .focusSection()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: focusedID) { _, newValue in
            onFocusItem?(items.first { $0.id == newValue })
            prefetchArtwork(around: newValue)
        }
        .onChange(of: firstItemFocus?.wrappedValue) { _, focused in
            // The first poster binds the caller's Bool (banner
            // move-down / screen default focus), not focusedID,
            // so report it through the same callback + prefetch
            // path as every other poster; otherwise returning
            // from its detail page lost restoration.
            if focused == true, let first = items.first {
                onFocusItem?(first)
                prefetchArtwork(around: first.id)
            }
        }
        .onAppear {
            // Restore: only the row containing the last focused
            // title claims focus, and tvOS scrolls it into view.
            if let restoreFocusID,
               items.contains(where: { $0.id == restoreFocusID }) {
                if restoreFocusID == items.first?.id,
                   let firstItemFocus {
                    firstItemFocus.wrappedValue = true
                } else {
                    focusedID = restoreFocusID
                }
            }
        }
    }

    private var isRTL: Bool {
        store.settings.language.layoutDirection == .rightToLeft
    }

    /// Warm the artwork cache for the next few posters so fast
    /// remote movement lands on decoded images instead of
    /// placeholders (item 17). The cache de-duplicates in-flight
    /// requests and caps its size, so this is fire-and-forget.
    private func prefetchArtwork(around focusedID: String?) {
        guard let focusedID,
              let index = items.firstIndex(
                where: { $0.id == focusedID }) else { return }
        let quality = store.settings.posterQuality
        let landscape = store.settings.posterShape == .landscape
        let cap = max(WamdaMetrics.posterWidth(store.settings) * 2.4,
                      WamdaMetrics.posterHeight(store.settings)) * 2
        for meta in items[index..<min(index + 7, items.count)] {
            let raw = landscape
                ? (meta.background ?? meta.poster) : meta.poster
            guard let url = ArtworkURL.upgraded(
                raw, quality: quality,
                kind: landscape ? .backdrop : .poster),
                  !url.isEmpty else { continue }
            Task.detached(priority: .utility) {
                _ = await ArtworkImageCache.shared.image(
                    urlString: url, maxPixelSize: cap)
            }
        }
    }
}

/// Full-screen empty state with a call to action (used before any add-on
/// is installed — the app ships empty by design).
struct EmptyStateView: View {
    @EnvironmentObject private var store: AppStore
    var symbol: String = "film"
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 28) {
            Image(systemName: symbol)
                .font(.system(size: 72))
                .foregroundColor(store.palette.secondaryText)
            Text(title)
                .font(WamdaTypography.displayFont(
                    store.settings, size: 44, weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .multilineTextAlignment(.center)
            Text(message)
                .font(WamdaTypography.font(store.settings,
                                           size: 27))
                .multilineTextAlignment(.center)
                .foregroundColor(store.palette.secondaryText)
                .frame(maxWidth: 900)
        }
        .padding(60)
        .background(
            RoundedRectangle(
                cornerRadius: store.palette.cardCornerRadius + 10,
                style: .continuous)
                .fill(store.palette.theme == .oledBlack
                      ? AnyShapeStyle(store.palette.surface)
                      : AnyShapeStyle(
                        .ultraThinMaterial.opacity(
                            store.palette.theme == .glass
                                ? 0.75 : 0.55)))
                .overlay(
                    RoundedRectangle(
                        cornerRadius: store.palette
                            .cardCornerRadius + 10,
                        style: .continuous)
                        .stroke(Color.white.opacity(
                            store.palette.theme == .glass
                                ? 0.20 : 0.08),
                                lineWidth: 1)))
        .padding(.horizontal, WamdaMetrics.sideMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
    }
}

// MARK: - Clock (glassy rounded capsule outline)
//
// Positioning/locale-side logic lives in RootView.

struct ClockCapsuleView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        TimelineView(.everyMinute) { context in
            Text(context.date, format: .dateTime.hour().minute())
                .font(WamdaTypography.displayFont(
                    store.settings, size: 30, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(.white)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 28)
                .frame(minHeight: WamdaMetrics.chipMinHeight)
                .background(
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.55),
                                         Color.white.opacity(0.18)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing),
                            lineWidth: 1.5))
                .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
        }
        .environment(\.locale, Locale(
            identifier: store.settings.language == .arabic
                ? "ar" : "en"))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Ratings chips (Origin-style compact labeled boxes)
//
// Used by Home hero and DetailView.

struct RatingsChipsRow: View {
    @EnvironmentObject private var store: AppStore
    let ratings: [TitleRating]

    var body: some View {
        HStack(spacing: 16) {
            ForEach(ratings) { rating in
                HStack(spacing: 10) {
                    Circle()
                        .fill(dotColor(rating.source))
                        .frame(width: 14, height: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(rating.display)
                            .font(WamdaTypography.displayFont(
                                store.settings, size: 28,
                                weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .fixedSize()
                        Text(rating.source.label)
                            .font(WamdaTypography.displayFont(
                                store.settings, size: WamdaMetrics.captionSize,
                                weight: .semibold))
                            .foregroundColor(.white.opacity(0.65))
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .frame(minHeight: 72)
                .background(
                    RoundedRectangle(cornerRadius: 16,
                                     style: .continuous)
                        .fill(.ultraThinMaterial.opacity(0.85)))
                .overlay(
                    RoundedRectangle(cornerRadius: 14,
                                     style: .continuous)
                        .stroke(Color.white.opacity(0.16),
                                lineWidth: 1))
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// Small brand-tinted dot per source (no logos bundled).
    private func dotColor(_ source: TitleRating.Source) -> Color {
        switch source {
        case .imdb: return Color(red: 0.96, green: 0.78, blue: 0.07)
        case .rottenTomatoes: return Color(red: 0.98, green: 0.20, blue: 0.16)
        case .metacritic: return Color(red: 0.20, green: 0.80, blue: 0.35)
        case .trakt: return Color(red: 0.93, green: 0.11, blue: 0.14)
        case .tmdb: return Color(red: 0.05, green: 0.71, blue: 0.85)
        }
    }
}

// MARK: - Screensaver (posters from the user's add-on catalogs)
//
// Presented by RootView's fullScreenCover. Artwork comes from
// catalog items already loaded on Home /
// Discover (`store.homeCatalogItems`), then My List; only when
// nothing has loaded yet does it fall back to a plain gradient.

struct ScreensaverPostersView: View {
    @EnvironmentObject private var store: AppStore
    var onExit: () -> Void
    @State private var index = 0
    @FocusState private var focused: Bool

    private struct Slide: Identifiable {
        var id: String
        var name: String
        var year: String?
        var artwork: String?
    }

    private var slides: [Slide] {
        var seen = Set<String>()
        var result: [Slide] = []
        for item in store.homeCatalogItems
        where (item.background ?? item.poster) != nil {
            guard seen.insert(item.id).inserted else { continue }
            result.append(Slide(
                id: item.id, name: item.name, year: item.displayYear,
                artwork: item.background ?? item.poster))
        }
        for item in store.myListItems
        where (item.background ?? item.poster) != nil {
            guard seen.insert(item.metaID).inserted else { continue }
            result.append(Slide(
                id: item.metaID, name: item.name,
                year: item.year.map(String.init),
                artwork: item.background ?? item.poster))
        }
        return Array(result.prefix(30))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if slides.isEmpty {
                // Nothing loaded yet: quiet gradient + name, no icon.
                LinearGradient(
                    colors: [store.palette.background,
                             Color.black],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing)
                    .ignoresSafeArea()
                VStack(spacing: 20) {
                    Text("Wamda")
                        .font(WamdaTypography.displayFont(
                            store.settings, size: 72, weight: .bold))
                        .foregroundColor(.white)
                    ClockCapsuleView()
                }
            } else {
                let slide = slides[index % slides.count]
                PosterImage(urlString: slide.artwork,
                            title: slide.name, kind: .backdrop,
                            qualityOverride: .uhd4k,
                            maxPixelSize: 2560)
                    .ignoresSafeArea()
                    .id(slide.id)
                    .transition(.opacity)
                LinearGradient(
                    colors: [.clear, .black.opacity(0.78)],
                    startPoint: .center, endPoint: .bottom)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                VStack {
                    Spacer()
                    HStack(alignment: .bottom, spacing: WamdaMetrics.itemSpacing) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(slide.name)
                                .font(WamdaTypography.displayFont(
                                    store.settings, size: 52,
                                    weight: .bold))
                                .foregroundColor(.white)
                                .lineLimit(2)
                            if let year = slide.year {
                                Text(year)
                                    .font(WamdaTypography.font(
                                        store.settings, size: 30))
                                    .foregroundColor(
                                        .white.opacity(0.8))
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        ClockCapsuleView()
                    }
                    .padding(.horizontal, WamdaMetrics.sideMargin)
                    .padding(.bottom, WamdaMetrics.verticalMargin)
                }
                .allowsHitTesting(false)
            }
            // Invisible full-screen focus target: any press exits.
            Button("") { onExit() }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.0))
                .focusEffectDisabled()
                .opacity(0.01)
                .focused($focused)
        }
        .onAppear { focused = true }
        .onExitCommand { onExit() }
        .onMoveCommand { _ in onExit() }
        .onPlayPauseCommand { onExit() }
        .task { await advanceLoop() }
    }

    @MainActor
    private func advanceLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, slides.count > 1 else {
                continue
            }
            withAnimation(.easeInOut(duration: 2)) {
                index += 1
            }
        }
    }
}

// MARK: - قائمتي fly animation (add flies to nav, remove fades)
//
// Adding to قائمتي (detail button, poster long-press, home hero)
// sends a poster thumbnail flying from the source poster to the
// قائمتي nav item, which pulses on arrival. Removal is a subtle
// fade/shrink in place — no flight, no pulse. The overlay is
// mounted by RootView above the NavigationStack, so it plays
// over pushed detail pages too (where the chrome itself is
// covered; the arrival ring drawn here still shows the target).
// Fully non-blocking: hit-testing off, no focusable content, and
// the underlying toggle has already applied before it starts.
//
// Frames: sources and the nav item report their global frames
// into AppStore from layout (plain storage, read at toggle
// time). This avoids anchorPreference plumbing through the
// NavigationStack, which does not reliably propagate anchors
// from pushed pages back to the root chrome.

/// Reports the global frame of the view it backgrounds as the
/// source poster for `metaID`. Attach via `.background(...)`.
struct PosterFrameReporter: View {
    @EnvironmentObject private var store: AppStore
    let metaID: String

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear {
                    store.notePosterFrame(
                        metaID: metaID,
                        frame: proxy.frame(in: .global))
                }
                .onChange(of: proxy.frame(in: .global)) { _, frame in
                    store.notePosterFrame(metaID: metaID, frame: frame)
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Reports the global frame of the قائمتي nav item (the flight
/// target), whichever chrome style is active. Attach via
/// `.background(...)` on that one nav button in RootView.
struct MyListNavFrameReporter: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear {
                    store.noteMyListNavFrame(
                        proxy.frame(in: .global))
                }
                .onChange(of: proxy.frame(in: .global)) { _, frame in
                    store.noteMyListNavFrame(frame)
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Full-screen, non-blocking overlay that plays the current
/// `store.myListFlight` event, if any.
struct MyListFlightOverlay: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        GeometryReader { geo in
            if let event = store.myListFlight {
                MyListFlightThumbnail(
                    event: event,
                    screenSize: geo.size,
                    target: targetPoint(in: geo.size))
                    .id(event.id)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Centre of the قائمتي nav item as last reported; before
    /// any report (or if chrome never laid out) fall back to the
    /// leading top corner, which is where the sidebar / minimal
    /// bar puts قائمتي — physical right in Arabic (RTL).
    private func targetPoint(in size: CGSize) -> CGPoint {
        if let frame = store.myListNavFrame {
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        let isRTL = store.settings.language.layoutDirection
            == .rightToLeft
        return CGPoint(x: isRTL ? size.width - 120 : 120, y: 110)
    }
}

/// One flight/fade, keyed by event ID so a rapid second toggle
/// replaces (and cancels) the first instead of stacking.
private struct MyListFlightThumbnail: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let event: MyListFlightEvent
    let screenSize: CGSize
    let target: CGPoint

    @State private var center: CGPoint?
    @State private var scale: CGFloat = 1
    @State private var opacity: Double = 0
    @State private var rotation: Double = 0
    @State private var ringScale: CGFloat = 0.5
    @State private var ringOpacity: Double = 0

    private var startCenter: CGPoint {
        if let from = event.from {
            return CGPoint(x: from.midX, y: from.midY)
        }
        return CGPoint(x: screenSize.width / 2,
                       y: screenSize.height / 2)
    }

    /// Thumbnail size: the source poster's width, clamped so a
    /// detail-page poster doesn't launch a billboard and a small
    /// grid card still reads clearly.
    private var thumbSize: CGSize {
        let width = min(max(event.from?.width ?? 220, 130), 260)
        return CGSize(width: width, height: width * 1.5)
    }

    var body: some View {
        ZStack {
            PosterImage(urlString: event.poster, title: event.title,
                        maxPixelSize: 520)
                .frame(width: thumbSize.width,
                       height: thumbSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 16,
                                            style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16,
                                     style: .continuous)
                        .stroke(Color.white.opacity(0.25),
                                lineWidth: 1))
                .shadow(color: .black.opacity(0.5),
                        radius: 18, y: 10)
                .scaleEffect(scale)
                .rotationEffect(.degrees(rotation))
                .opacity(opacity)
                .position(center ?? startCenter)
            // Arrival ring around the قائمتي nav item.
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(store.palette.accent, lineWidth: 4)
                .frame(width: 170, height: 86)
                .scaleEffect(ringScale)
                .opacity(ringOpacity)
                .position(target)
        }
        .task { await run() }
    }

    @MainActor
    private func run() async {
        if event.adding {
            if reduceMotion {
                // No flight: just the arrival pulse at قائمتي.
                await pulse()
            } else {
                center = startCenter
                opacity = 1
                // Brief pop so the eye catches the thumbnail
                // lifting off the source poster, then fly.
                withAnimation(.easeOut(duration: 0.14)) {
                    scale = 1.06
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.72)) {
                    center = target
                    scale = 0.16
                    rotation = -5
                }
                withAnimation(.easeIn(duration: 0.3).delay(0.48)) {
                    opacity = 0
                }
                try? await Task.sleep(nanoseconds: 720_000_000)
                guard !Task.isCancelled else { return }
                await pulse()
            }
        } else {
            // Removal: subtle fade/shrink where the poster is.
            center = startCenter
            opacity = 0.95
            let duration = reduceMotion ? 0.2 : 0.45
            withAnimation(.easeOut(duration: duration)) {
                scale = 0.92
                opacity = 0
            }
            try? await Task.sleep(
                nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
        }
        if store.myListFlight?.id == event.id {
            store.myListFlight = nil
        }
    }

    /// Highlight pulse on arrival: ring expands/fades here, and
    /// the nav item itself pulses via `myListPulseCount`.
    @MainActor
    private func pulse() async {
        store.myListPulseCount += 1
        ringScale = 0.55
        ringOpacity = 0.95
        withAnimation(.easeOut(duration: 0.5)) {
            ringScale = 1.55
            ringOpacity = 0
        }
        try? await Task.sleep(nanoseconds: 520_000_000)
    }
}
