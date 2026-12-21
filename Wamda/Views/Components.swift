import SwiftUI
import UIKit

/// Built-in profile avatar: one of the 20 embedded cinematic scene
/// images (`ProfileAvatarImages`), fill-cropped in a rounded square
/// with a subtle border and glow. Falls back to a gradient + SF
/// Symbol if the embedded image ever fails to decode.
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
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22,
                                    style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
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

    func makeBody(configuration: Configuration) -> some View {
        FocusButtonBody(configuration: configuration,
                        cornerRadius: cornerRadius, scale: scale)
    }

    private struct FocusButtonBody: View {
        @EnvironmentObject private var store: AppStore
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration
        let cornerRadius: CGFloat
        let scale: CGFloat

        var body: some View {
            configuration.label
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius,
                                     style: .continuous)
                        .stroke(store.palette.accent,
                                lineWidth: isFocused ? 4 : 0))
                .shadow(color: isFocused
                        ? store.palette.accent.opacity(0.35) : .clear,
                        radius: 18, y: 6)
                .scaleEffect(configuration.isPressed
                             ? 0.98 : (isFocused ? scale : 1))
                .animation(.easeOut(duration: 0.18), value: isFocused)
                .animation(.easeOut(duration: 0.12),
                           value: configuration.isPressed)
        }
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
                    .foregroundColor(store.palette.accent.opacity(0.8))
                if !title.isEmpty {
                    Text(title)
                        .font(.caption)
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
        let base = store.settings.posterSize.width
        return store.settings.posterShape == .landscape ? base * 1.5 : base
    }
    private var height: CGFloat {
        baseWidth / store.settings.posterShape.aspectRatio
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

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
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
            .clipShape(RoundedRectangle(cornerRadius: 20,
                                        style: .continuous))
            // Focus shine: a soft light sheen sweeps across
            // the focused poster (see PosterShineSweep). Width
            // tracks the morph so the sweep stays clipped to the
            // card at every intermediate size.
            .overlay {
                if isFocused && !reduceMotion {
                    PosterShineSweep(width: currentWidth,
                                     height: height)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 20,
                                 style: .continuous)
                    .stroke(Color.white.opacity(0.10),
                            lineWidth: 1))
            .overlay(alignment: .topLeading) {
                badges
                    .padding(10)
            }
            .shadow(color: .black.opacity(0.45),
                    radius: 16, y: 8)
            if showPosterTitle {
                // Complete titles: wrap to two lines, never clip a
                // word in half; fixed two-line height keeps rows even.
                Text(meta.name)
                    .font(.system(size: 25 * store.settings.textSize.scale,
                                  weight: .semibold,
                                  design: store.settings.fontChoice.design))
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .foregroundColor(store.palette.primaryText)
                    // Title keeps the portrait width during the
                    // morph: animating it would re-wrap the text
                    // every frame.
                    .frame(width: baseWidth,
                           height: 68 * store.settings.textSize.scale,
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
        .background(PosterFrameReporter(metaID: meta.id))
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
            .font(.system(size: 18, weight: .semibold))
            .foregroundColor(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.65))
            .cornerRadius(8)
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
            .clipShape(RoundedRectangle(cornerRadius: 20,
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
    let title: String
    let items: [MetaPreview]
    /// Optional focus callback (Home poster-focus preview).
    var onFocusItem: ((MetaPreview?) -> Void)? = nil
    @FocusState private var focusedID: String?

    init(title: String, items: [MetaPreview],
         onFocusItem: ((MetaPreview?) -> Void)? = nil) {
        self.title = title
        // Stable, unique IDs: add-on catalogs sometimes repeat a
        // title; duplicate ForEach IDs cause disappearing cells and
        // focus jumps, so de-duplicate once here (not in body).
        var seen = Set<String>()
        self.items = Array(items.filter {
            seen.insert($0.id).inserted
        }.prefix(60))
        self.onFocusItem = onFocusItem
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(store.palette.accent)
                    .frame(width: 7, height: 38)
                Text(title)
                    .font(.system(size: 36 * store.settings.textSize.scale,
                                  weight: .bold,
                                  design: store.settings.fontChoice.design))
                    .foregroundColor(store.palette.primaryText)
                    // Full row titles: wrap to two lines / scale
                    // instead of clipping («TMDB Trending» was cut).
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                if !items.isEmpty {
                    Text("\(items.count)")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundColor(store.palette.secondaryText)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                        .background(store.palette.surface)
                        .cornerRadius(12)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 60)

            if items.isEmpty {
                Text(store.tr("لا يوجد محتوى بعد", "Nothing here yet"))
                    .foregroundColor(store.palette.secondaryText)
                    .padding(.horizontal, 60)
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
                    LazyHStack(alignment: .top, spacing: 32) {
                        ForEach(items) { meta in
                            NavigationLink(value: meta) {
                                PosterCard(meta: meta,
                                           morphsOnFocus: true)
                            }
                            .buttonStyle(WamdaFocusButtonStyle())
                            .focused($focusedID, equals: meta.id)
                        }
                    }
                    .padding(.horizontal, 60)
                    // Room for the focus ring + subtle scale so the
                    // focused poster is never clipped by the row.
                    .padding(.vertical, 24)
                }
                .environment(\.layoutDirection, .leftToRight)
                .frame(maxWidth: .infinity)
                .focusSection()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: focusedID) { _, newValue in
            onFocusItem?(items.first { $0.id == newValue })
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
        VStack(spacing: 24) {
            Image(systemName: symbol)
                .font(.system(size: 72))
                .foregroundColor(store.palette.accent)
            Text(title)
                .font(.title.bold())
                .foregroundColor(store.palette.primaryText)
                .multilineTextAlignment(.center)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundColor(store.palette.secondaryText)
                .frame(maxWidth: 900)
        }
        .padding(64)
        .background(
            RoundedRectangle(cornerRadius: 32, style: .continuous)
                .fill(.ultraThinMaterial.opacity(0.55))
                .overlay(
                    RoundedRectangle(cornerRadius: 32,
                                     style: .continuous)
                        .stroke(Color.white.opacity(0.08),
                                lineWidth: 1)))
        .padding(.horizontal, 140)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
    }
}

// MARK: - Clock (glassy rounded capsule outline)
//
// Integration (RootView worker): replace `clockView`'s body with
// `ClockCapsuleView()` — positioning/locale-side logic stays there.

struct ClockCapsuleView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        TimelineView(.everyMinute) { context in
            Text(context.date, format: .dateTime.hour().minute())
                .font(.system(size: 30, weight: .semibold,
                              design: .rounded))
                .monospacedDigit()
                .foregroundColor(.white)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 26)
                .padding(.vertical, 12)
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
// Integration (DetailView worker): replace the inline ratings HStack
// in DetailView with `RatingsChipsRow(ratings: ratings)`.

struct RatingsChipsRow: View {
    @EnvironmentObject private var store: AppStore
    let ratings: [TitleRating]

    var body: some View {
        HStack(spacing: 14) {
            ForEach(ratings) { rating in
                HStack(spacing: 10) {
                    Circle()
                        .fill(dotColor(rating.source))
                        .frame(width: 14, height: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(rating.display)
                            .font(.system(size: 28, weight: .bold,
                                          design: .rounded))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .fixedSize()
                        Text(rating.source.label)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(.white.opacity(0.65))
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 14,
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
// Integration (RootView worker): present `ScreensaverPostersView`
// from the existing fullScreenCover instead of the local
// `ScreensaverView` (which shows the Wamda word when My List is
// empty). Artwork comes from catalog items already loaded on Home /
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
                        .font(.system(size: 72, weight: .bold,
                                      design: .rounded))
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
                    HStack(alignment: .bottom, spacing: 32) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(slide.name)
                                .font(.system(size: 52, weight: .bold))
                                .foregroundColor(.white)
                                .lineLimit(2)
                            if let year = slide.year {
                                Text(year)
                                    .font(.system(size: 30))
                                    .foregroundColor(
                                        .white.opacity(0.8))
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        ClockCapsuleView()
                    }
                    .padding(64)
                }
                .allowsHitTesting(false)
            }
            // Invisible full-screen focus target: any press exits.
            Button("") { onExit() }
                .opacity(0.01)
                .focused($focused)
        }
        .onAppear { focused = true }
        .onExitCommand { onExit() }
        .onMoveCommand { _ in onExit() }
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
