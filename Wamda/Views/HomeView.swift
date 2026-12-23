import SwiftUI

/// Home screen: full-screen banner + أكمل المشاهدة (Continue
/// Watching, above everything, only when progress exists) +
/// the curated poster rows in fixed order (2026-12-22):
/// 1 أفضل اختياراتنا،
/// 2 أفضل ١٠ مسلسلات، 3 أفضل ١٠ أفلام، 4 مسلسلات رائجة،
/// 5 أفلام رائجة، 6 مسلسلات جديدة، 7 أفلام جديدة،
/// 8 مجموعات المنصات (animated platform tiles; pressing one
/// shows that platform's series). Rows are derived from the
/// enabled add-ons' catalogs/metadata — catalog names/ids
/// classify popular/new/top-rated/platform, ratings and
/// years break ties — never from invented data. A row with
/// no backing data is omitted; the platform row falls back
/// to honest tiles that say the add-ons expose no platform
/// catalog/metadata instead of fabricating series.
///
/// Layout (2026-12-22): the banner artwork fills the whole
/// first screen and extends DOWNWARD past it (1320 tall),
/// BEHIND the first poster row — the row overlaps it in
/// the bottom quarter (posters start ~y=824) — and its
/// bottom edge gradient-fades into the page background
/// (mask + readability gradient), never a hard cut.
/// Scrolling down moves banner and rows together like one page. The banner CONTAINER is
/// only 704 tall in the stack (artwork overflows it,
/// unclipped, behind the row): the old 1080 container plus
/// a -376 negative padding on the first row left that row
/// outside the LazyVStack's estimated visible region, so
/// it was intermittently never instantiated — banner-down
/// then assigned focus to a poster that did not exist, the
/// assignment was dropped, and Home sat stuck on the
/// banner. With the row at its natural layout position it
/// always materializes. Mid-scroll, Home reports its
/// scroll offset so RootView fades the top bar/logo/clock
/// out instead of covering posters.
///
/// Remote model — one focus state for the whole screen, no
/// focus traps:
///   * Launch/splash lands on the banner (default focus).
///   * Banner: left/right switches title (mirrored in RTL),
///     Select opens it, up goes to the nav pill, down goes
///     to the first poster of the first row. All four moves
///     are handled explicitly because the banner intercepts
///     move commands for title switching.
///   * Poster rows use the native tvOS focus engine
///     (left/right within a row, up/down between rows, up
///     from the first row back to the banner, up again to
///     the nav). Nothing intercepts their moves.
///   * Returning from a detail page restores focus (and
///     therefore scroll position) to the exact poster/banner
///     that was opened; rows never claim focus on appear.
/// Focus is frosted snowy glass + scale (item 8), never
/// orange. Exactly one FocusState in the app is non-nil at
/// a time (Home <-> chrome handoffs resign the other side);
/// two live states snapping focus back was the stuck nav
/// indicator. The banner's FOCUSABLE frame starts below
/// the nav bar — it used to overlap the pill, so the focus
/// engine preferred the huge banner over the pill item to
/// the right and arrows appeared dead.
struct HomeView: View {
    /// Launch-only initial-focus claim, owned by RootView so
    /// returning to Home from another section does not yank
    /// focus out of the chrome.
    @Binding var initialFocusClaimed: Bool
    /// True while Home is scrolled past the banner: RootView
    /// fades the top bar, logo and clock out so they never
    /// cover posters mid-scroll.
    @Binding var chromeFaded: Bool
    /// True while the splash or the «من يشاهد؟» picker owns
    /// focus: Home must not claim focus behind them. When it
    /// clears, the pending launch claim runs.
    var focusBlocked: Bool = false
    /// True only while the launch splash is on screen:
    /// catalog fetching, poster decoding and hero rotation
    /// behind the splash made its animation lag. Heavy work
    /// starts when the splash finishes (the profile picker
    /// then covers the load). Local rows still render.
    var deferHeavyLoad: Bool = false
    @EnvironmentObject private var store: AppStore
    @Environment(\.wamdaLeadingChromeInset)
    private var leadingChromeInset
    @State private var rowItems: [String: [MetaPreview]] = [:]
    @State private var isLoadingCatalogs = false
    @State private var catalogsLoadedOnce = false
    @State private var loadError: String?
    @State private var recommendations: [MetaPreview] = []
    @State private var recommendationsLoaded = false
    // Banner trailer preview (resting on the banner only;
    // poster focus no longer re-pins the banner — that made
    // the banner change under the rows and confused
    // left/right title switching).
    @State private var previewItem: MetaPreview?
    @State private var previewTrailer: AddonStream?
    @State private var previewTask: Task<Void, Never>?
    @State private var showTonight = false
    // Hero rotation
    @State private var heroIndex = 0
    /// Bumped on manual left/right banner moves so the rotation
    /// timer restarts from zero afterwards.
    @State private var heroManualToken = 0
    /// Catalog rows rebuilt directly from enabled add-ons when
    /// the configured/synthesized rows yield nothing (item 18:
    /// Home showed «ما وصل محتوى» despite installed add-ons).
    @State private var fallbackCatalogRows: [HomeRowConfig] = []
    @State private var reloadToken = 0
    @State private var lastCatalogAttempt = Date.distantPast
    /// Monotonic catalog-load generation. A superseded load
    /// (add-on/profile/row change cancels the .task) must
    /// never publish rows, errors, or "loaded once" over the
    /// newer load — that race intermittently blanked posters
    /// and claimed focus on the empty/retry state.
    @State private var catalogLoadGeneration = 0
    /// Focus-claim retries left (see claimInitialFocusIfNeeded).
    @State private var focusClaimAttempts = 0
    /// The single Home focus state. `nil` means focus is in
    /// the chrome (nav pill) or another screen.
    @FocusState private var focus: HomeFocus?
    /// Last non-nil Home focus, for detail-return restore.
    @State private var lastHomeFocus: HomeFocus?
    /// Set when Home disappears under a pushed page; the next
    /// appear restores `lastHomeFocus` exactly once. Section
    /// switches destroy HomeView, so they never restore —
    /// focus stays in the chrome the user is navigating.
    @State private var awaitingReturn = false
    /// Splash finished before a banner/rows had loaded: claim
    /// focus as soon as a target exists.
    @State private var pendingForcedFocus = false
    /// Cached banner candidates: the strict filter scans every
    /// catalog item, so it runs when catalogs/recommendations/
    /// language change — never per focus move or body pass.
    @State private var cachedHeroCandidates: [MetaPreview] = []
    /// Curated rows 1-7 + platform collections (row 8),
    /// rebuilt when catalogs/recommendations/platform
    /// fetches/language/profile change — never per body pass.
    @State private var cachedDisplayRows: [DisplayRow] = []
    @State private var cachedPlatforms: [PlatformCollection] = []
    /// Cached row configuration + Continue Watching row +
    /// progress. visibleRows scans settings/add-ons and
    /// synthesizes catalog rows; continueRow/progress scanned
    /// the profile — all three ran on every body pass, i.e.
    /// on every arrow press (left-arrow lag). They refresh
    /// when their inputs change, never per focus move.
    @State private var cachedVisibleRows: [HomeRowConfig] = []
    @State private var visibleRowsCacheReady = false
    @State private var cachedContinueRow: DisplayRow?
    @State private var cachedContinueProgress:
        [String: Double] = [:]
    /// Debounce for catalog-driven recompute: each catalog
    /// arrival used to rebuild the whole pool/hero/curated
    /// rows immediately (O(catalogs x items) per load).
    @State private var curatedRefreshTask: Task<Void, Never>?
    /// Recommendations generation (profile/language switch
    /// supersedes an in-flight Trakt load).
    @State private var recommendationsGeneration = 0
    /// Platform items fetched via manifest-declared extras
    /// (e.g. a catalog whose genre/provider options include
    /// "Netflix"), keyed by platform id. Catalogs NAMED for a
    /// platform arrive through the normal catalog pool.
    @State private var platformExtraItems:
        [String: [MetaPreview]] = [:]
    /// Pressed platform tile: its series sheet.
    @State private var selectedPlatform: PlatformCollection?
    /// Focus-loss watchdog bookkeeping: chrome (nav pill /
    /// launch picker) legitimately owns focus after a resign
    /// notification or a banner move-up; any other focus-nil
    /// while Home is visible is a dropped assignment (hero
    /// identity change, lazy row churn) and gets restored.
    @State private var chromeOwnsFocus = false
    @State private var homeVisible = false
    @State private var focusWatchdogToken = 0
    /// Retry scroll target for a banner-down whose first
    /// poster was not yet materialized.
    @State private var scrollToRowID: String?
    @State private var scrollToRowToken = 0

    /// Every focusable stop on Home.
    enum HomeFocus: Hashable {
        case banner
        case tonight
        case onboarding
        case retry
        /// Empty-state «قسم الإضافات» button. It had no focus
        /// binding, so focusing it read as focus == nil and
        /// the watchdog yanked focus back to Retry.
        case emptyAddons
        case poster(rowID: String, itemID: String)
        case platform(id: String)
    }

    /// One rendered poster row (non-empty rows only).
    private struct DisplayRow: Identifiable {
        let id: String
        let title: String
        let items: [MetaPreview]
        /// Top-10 rows draw a rank number on each poster.
        var ranked: Bool = false
    }

    /// Rows 1-7 in their fixed order (cached; see
    /// refreshCuratedRows). Row 8, the platform collections,
    /// renders after them from `platformCollections`.
    private var displayRows: [DisplayRow] {
        cachedDisplayRows
    }

    /// أكمل المشاهدة: rendered ABOVE rows 1-8 (it used to be
    /// loaded into rowItems by loadLocalRows but never drawn,
    /// so progress never showed on Home). Data is the local
    /// row loadLocalRows already builds — Wamda + Trakt/Infuse
    /// progress, newest first, de-duplicated. Omitted when
    /// empty or when the user hid the row in settings.
    private var continueRow: DisplayRow? {
        cachedContinueRow
    }

    /// Saved progress per continue item (type-scoped key),
    /// for the bar under each poster.
    private var continueProgress: [String: Double] {
        cachedContinueProgress
    }

    /// Rebuild the Continue Watching cache from local rows.
    /// Called when local rows/curated rows refresh — never
    /// from body.
    private func refreshContinueCache() {
        guard let config = visibleRows.first(
                where: { $0.kind == .continueWatching }),
              let rawItems = rowItems[config.id],
              !rawItems.isEmpty else {
            cachedContinueRow = nil
            cachedContinueProgress = [:]
            return
        }
        let items = rawItems.deduplicatedByTypeScopedID()
        cachedContinueRow = DisplayRow(
            id: config.id,
            title: store.tr("أكمل المشاهدة",
                            "Continue Watching"),
            items: items)
        var progress: [String: Double] = [:]
        for item in store.activeProfile.continueItems
        where item.progress > 0 && item.progress < 0.95 {
            let key = item.type.lowercased()
                + "|" + item.metaID
            progress[key] = item.progress
        }
        for item in items
        where progress[item.typeScopedID] == nil {
            if let value = store.activeProfile
                .progress[item.id], value > 0 {
                progress[item.typeScopedID] = value
            }
        }
        cachedContinueProgress = progress
    }

    private func refreshVisibleRows() {
        cachedVisibleRows = computeVisibleRows()
        visibleRowsCacheReady = true
    }

    /// Immediate hero + curated rebuild (profile/language/
    /// kids changes must refilter now, not after a debounce).
    private func refreshRowsNow() {
        curatedRefreshTask?.cancel()
        curatedRefreshTask = nil
        refreshVisibleRows()
        refreshHeroCandidates()
        refreshCuratedRows()
    }

    /// Coalesced rebuild for catalog arrivals: progressive
    /// publishing stays, but the pool/hero/curated recompute
    /// runs once the arrivals settle (~120ms), not per row.
    private func scheduleCuratedRefresh() {
        curatedRefreshTask?.cancel()
        curatedRefreshTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            refreshHeroCandidates()
            refreshCuratedRows()
        }
    }

    /// Every poster row in render order: Continue Watching
    /// first, then curated rows 1-7 (row 8 is platform
    /// tiles). Focus targets, restore validation and the
    /// chrome fade all speak this order.
    private var posterRows: [DisplayRow] {
        (continueRow.map { [$0] } ?? []) + displayRows
    }

    private var platformCollections: [PlatformCollection] {
        cachedPlatforms
    }

    // MARK: Curated rows from catalogs/metadata
    //
    // The pool is every item the enabled add-ons' catalogs
    // actually returned (configured/synthesized/fallback
    // catalog rows; hidden rows stay excluded), plus Trakt
    // recommendations. Catalog name/id classify each item
    // as popular / new / top-rated / platform; item rating,
    // year and catalog rank break ties. Nothing is invented:
    // a row whose classification and fallback both come up
    // short is omitted rather than padded.

    private struct PoolItem {
        var item: MetaPreview
        var order: Int
        var bestRank: Int
        var popularRank: Int?
        var newRank: Int?
        var topRank: Int?
        var platformIDs: Set<String> = []
        var isRecommendation = false

        var isSeries: Bool {
            ["series", "tv", "show"].contains(
                item.type.lowercased())
        }
        var isMovie: Bool {
            ["movie", "film"].contains(
                item.type.lowercased())
        }
        var rating: Double { item.imdbRating?.value ?? 0 }
    }

    private func refreshCuratedRows() {
        let pool = catalogPool()
        cachedDisplayRows = curatedRows(from: pool)
        cachedPlatforms = platformCollections(from: pool)
        refreshContinueCache()
    }

    private func catalogPool() -> [PoolItem] {
        var byKey: [String: PoolItem] = [:]
        var order = 0
        func ingest(_ item: MetaPreview, rank: Int,
                    catalogHaystack: String,
                    isRecommendation: Bool = false) {
            guard item.poster != nil
                    || item.background != nil,
                  !Self.isUtilityEntry(item) else { return }
            let type = item.type.lowercased()
            guard ["movie", "film", "series", "tv", "show"]
                .contains(type) else { return }
            let key = "\(type)|\(item.id)"
            let popular = Self.catalogIsPopular(catalogHaystack)
            let isNew = Self.catalogIsNew(catalogHaystack)
            let top = Self.catalogIsTop(catalogHaystack)
            let platforms = Self.platformIDs(
                inCatalogText: catalogHaystack)
            if var existing = byKey[key] {
                // Keep the richest metadata copy; union the
                // classifications from every catalog the
                // title appeared in.
                if Self.metadataScore(item)
                    > Self.metadataScore(existing.item) {
                    existing.item = item
                }
                existing.bestRank = min(existing.bestRank, rank)
                if popular {
                    existing.popularRank = min(
                        existing.popularRank ?? rank, rank)
                }
                if isNew {
                    existing.newRank = min(
                        existing.newRank ?? rank, rank)
                }
                if top {
                    existing.topRank = min(
                        existing.topRank ?? rank, rank)
                }
                existing.platformIDs.formUnion(platforms)
                existing.isRecommendation =
                    existing.isRecommendation
                    || isRecommendation
                byKey[key] = existing
            } else {
                order += 1
                byKey[key] = PoolItem(
                    item: item, order: order,
                    bestRank: rank,
                    popularRank: popular ? rank : nil,
                    newRank: isNew ? rank : nil,
                    topRank: top ? rank : nil,
                    platformIDs: platforms,
                    isRecommendation: isRecommendation)
            }
        }
        var seenRowIDs = Set<String>()
        for row in visibleRows where row.kind == .catalog {
            guard seenRowIDs.insert(row.id).inserted,
                  let items = rowItems[row.id] else { continue }
            let haystack = (row.title + " "
                + (row.catalogID ?? "") + " "
                + (row.catalogType ?? "")).lowercased()
            for (rank, item) in items.enumerated() {
                ingest(item, rank: rank,
                       catalogHaystack: haystack)
            }
        }
        for (rank, item) in recommendations.enumerated() {
            ingest(item, rank: rank, catalogHaystack: "",
                   isRecommendation: true)
        }
        return store.kidsFiltered(
            byKey.values.sorted { $0.order < $1.order }
                .map(\.item))
            .compactMap { kept in
                byKey["\(kept.type.lowercased())|\(kept.id)"]
            }
    }

    private static func metadataScore(
        _ item: MetaPreview) -> Int {
        var score = 0
        if item.poster != nil { score += 2 }
        if item.background != nil { score += 2 }
        if item.description?.isEmpty == false { score += 1 }
        if item.imdbRating != nil { score += 1 }
        if item.yearValue != nil { score += 1 }
        if item.genres?.isEmpty == false { score += 1 }
        return score
    }

    private static func catalogIsPopular(
        _ haystack: String) -> Bool {
        ["popular", "trending", "رائج", "شائع",
         "الأكثر مشاهدة", "الأكثر رواج", "شعبية"]
            .contains { haystack.contains($0) }
    }

    private static func catalogIsNew(
        _ haystack: String) -> Bool {
        ["latest", "recent", "new ", "new_", "new-",
         "now playing", "in theaters", "this week",
         "جديد", "أحدث", "حديث"]
            .contains { haystack.contains($0) }
            || haystack.hasSuffix("new")
    }

    private static func catalogIsTop(
        _ haystack: String) -> Bool {
        if ["top rated", "top-rated", "top_rated", "best",
            "imdbrating", "imdb rating", "highest rated",
            "top 10", "top10", "أعلى تقييم", "الأفضل"]
            .contains(where: { haystack.contains($0) }) {
            return true
        }
        // A bare "top" token (Cinemeta's catalog id is
        // literally "top"); substring alone would match
        // unrelated words.
        let tokens = haystack.split(
            whereSeparator: { !$0.isLetter && !$0.isNumber })
        return tokens.contains("top")
    }

    /// Editorial score for أفضل اختياراتنا: rating first,
    /// then real artwork/synopsis, recency, and how the
    /// add-ons themselves ranked the title.
    private func pickScore(_ entry: PoolItem) -> Double {
        var score = entry.rating * 10
        if Self.isBannerWorthy(entry.item) { score += 15 }
        if entry.item.poster != nil { score += 5 }
        if entry.item.background != nil { score += 5 }
        if let year = entry.item.yearValue {
            score += Double(min(max(year - 2015, 0), 10))
        }
        if entry.popularRank != nil { score += 8 }
        if entry.topRank != nil { score += 8 }
        if entry.newRank != nil { score += 4 }
        if entry.isRecommendation { score += 12 }
        score += Double(max(0, 10 - entry.bestRank)) * 0.5
        return score
    }

    private func curatedRows(
        from pool: [PoolItem]) -> [DisplayRow] {
        guard !pool.isEmpty else { return [] }
        let series = pool.filter(\.isSeries)
        let movies = pool.filter(\.isMovie)

        func top10(_ entries: [PoolItem]) -> [PoolItem] {
            // A top-rated catalog's own order is the ranking
            // when one exists; otherwise rating decides.
            let ranked = entries.sorted { a, b in
                let aTop = a.topRank ?? Int.max
                let bTop = b.topRank ?? Int.max
                if aTop != bTop { return aTop < bTop }
                if a.rating != b.rating {
                    return a.rating > b.rating
                }
                return pickScore(a) > pickScore(b)
            }
            return Array(ranked.prefix(10))
        }
        let topSeries = top10(series)
        let topMovies = top10(movies)
        let topIDs = Set((topSeries + topMovies)
            .map { "\($0.item.type.lowercased())|\($0.item.id)" })

        // 1 — أفضل اختياراتنا: best-scored mix of series and
        // movies, skipping the Top-10 titles when enough
        // other strong titles exist so rows 1-3 do not just
        // repeat each other.
        func picks() -> [MetaPreview] {
            var candidates = pool.sorted {
                pickScore($0) > pickScore($1)
            }
            let withoutTop = candidates.filter {
                !topIDs.contains(
                    "\($0.item.type.lowercased())|\($0.item.id)")
            }
            if withoutTop.count >= 12 {
                candidates = withoutTop
            }
            var pickedSeries = candidates.filter(\.isSeries)
            var pickedMovies = candidates.filter(\.isMovie)
            var result: [PoolItem] = []
            // Alternate series/movie, stronger head first,
            // so the row is a mix whenever both exist.
            while result.count < 20,
                  !pickedSeries.isEmpty
                    || !pickedMovies.isEmpty {
                let takeSeries: Bool
                if pickedMovies.isEmpty {
                    takeSeries = true
                } else if pickedSeries.isEmpty {
                    takeSeries = false
                } else {
                    takeSeries = pickScore(pickedSeries[0])
                        >= pickScore(pickedMovies[0])
                }
                result.append(takeSeries
                    ? pickedSeries.removeFirst()
                    : pickedMovies.removeFirst())
            }
            return result.map(\.item)
        }

        func popular(_ entries: [PoolItem],
                     excluding: Set<String>)
            -> [MetaPreview] {
            // Popular/trending catalog order when the add-ons
            // declare one; otherwise catalog order itself
            // (catalogs are popularity-sorted by convention).
            var ranked = entries.sorted { a, b in
                let aRank = a.popularRank ?? Int.max
                let bRank = b.popularRank ?? Int.max
                if aRank != bRank { return aRank < bRank }
                if a.bestRank != b.bestRank {
                    return a.bestRank < b.bestRank
                }
                return a.order < b.order
            }
            let withoutExcluded = ranked.filter {
                !excluding.contains(
                    "\($0.item.type.lowercased())|\($0.item.id)")
            }
            if withoutExcluded.count >= 8 {
                ranked = withoutExcluded
            }
            return Array(ranked.prefix(30)).map(\.item)
        }

        func new(_ entries: [PoolItem],
                 excluding: Set<String>) -> [MetaPreview] {
            // "New" means recent: a known-old title never
            // belongs here, even when an add-on's "new"
            // catalog lists it (newly ADDED old movies were
            // filling مسلسلات/أفلام جديدة). Unknown year is
            // kept only from a declared new catalog.
            let currentYear = Calendar.current.component(
                .year, from: Date())
            func isRecent(_ entry: PoolItem) -> Bool {
                guard let year = entry.item.yearValue
                else { return false }
                return year >= currentYear - 2
            }
            let fromNewCatalogs = entries
                .filter { $0.newRank != nil }
                .filter {
                    $0.item.yearValue == nil || isRecent($0)
                }
                .sorted {
                    ($0.newRank ?? Int.max)
                        < ($1.newRank ?? Int.max)
                }
            var ranked: [PoolItem]
            if fromNewCatalogs.count >= 4 {
                ranked = fromNewCatalogs
            } else {
                // Fallback: recent years only. When fewer
                // than a row's worth exist the row is omitted
                // (minimum in `add`) — never pad it with old
                // titles labelled "جديد".
                ranked = entries.filter(isRecent)
                    .sorted { a, b in
                        let aYear = a.item.yearValue ?? 0
                        let bYear = b.item.yearValue ?? 0
                        if aYear != bYear {
                            return aYear > bYear
                        }
                        return pickScore(a) > pickScore(b)
                    }
            }
            let withoutExcluded = ranked.filter {
                !excluding.contains(
                    "\($0.item.type.lowercased())|\($0.item.id)")
            }
            if withoutExcluded.count >= 8 {
                ranked = withoutExcluded
            }
            return Array(ranked.prefix(30)).map(\.item)
        }

        let popularSeries = popular(series, excluding: topIDs)
        let popularMovies = popular(movies, excluding: topIDs)
        let popularIDs = Set((popularSeries + popularMovies)
            .map { "\($0.type.lowercased())|\($0.id)" })

        var rows: [DisplayRow] = []
        func add(_ id: String, _ arabic: String,
                 _ english: String, _ items: [MetaPreview],
                 minimum: Int, ranked: Bool = false) {
            let unique = items.deduplicatedByTypeScopedID()
            guard unique.count >= minimum else { return }
            rows.append(DisplayRow(
                id: id, title: store.tr(arabic, english),
                items: unique, ranked: ranked))
        }
        // The fixed order. Empty/short rows are omitted;
        // the relative order never changes.
        add("curated.picks", "أفضل اختياراتنا",
            "Our Top Picks", picks(), minimum: 3)
        add("curated.topSeries", "أفضل ١٠ مسلسلات",
            "Top 10 Series", topSeries.map(\.item),
            minimum: 4, ranked: true)
        add("curated.topMovies", "أفضل ١٠ أفلام",
            "Top 10 Movies", topMovies.map(\.item),
            minimum: 4, ranked: true)
        add("curated.popularSeries", "مسلسلات رائجة",
            "Popular Series", popularSeries, minimum: 3)
        add("curated.popularMovies", "أفلام رائجة",
            "Popular Movies", popularMovies, minimum: 3)
        add("curated.newSeries", "مسلسلات جديدة",
            "New Series",
            new(series, excluding: popularIDs), minimum: 3)
        add("curated.newMovies", "أفلام جديدة",
            "New Movies",
            new(movies, excluding: popularIDs), minimum: 3)
        return rows
    }

    // MARK: Streaming-platform collections (row 8)
    //
    // A platform is real here only when the add-ons say so:
    // a catalog named/id'd for it, or a catalog extra
    // (genre/provider/network/…) whose declared options
    // include it — those are fetched with that extra in
    // loadCatalogRows and land in platformExtraItems.
    // Item metadata carries no network field, so nothing is
    // guessed from genres or titles. With no platform data
    // at all, the row shows the well-known platforms as
    // honest fallback tiles (detected == false): pressing
    // one explains that the add-ons expose no platform
    // catalog/metadata, instead of showing invented series.

    struct PlatformCollection: Identifiable, Hashable {
        var id: String
        var name: String
        var series: [MetaPreview]
        var movies: [MetaPreview]
        /// False only for the honest-fallback tiles.
        var detected: Bool
    }

    private struct PlatformDef {
        var id: String
        var name: String
        var aliases: [String]
    }

    private static let platformDefs: [PlatformDef] = [
        .init(id: "netflix", name: "Netflix",
              aliases: ["netflix", "نتفليكس"]),
        .init(id: "max", name: "Max",
              aliases: ["hbo max", "hbo", "max"]),
        .init(id: "apple", name: "Apple TV+",
              aliases: ["apple tv", "appletv",
                        "apple originals", "آبل"]),
        .init(id: "disney", name: "Disney+",
              aliases: ["disney", "ديزني"]),
        .init(id: "prime", name: "Prime Video",
              aliases: ["prime video", "amazon prime",
                        "amazon", "برايم"]),
        .init(id: "paramount", name: "Paramount+",
              aliases: ["paramount"]),
        .init(id: "hulu", name: "Hulu",
              aliases: ["hulu"]),
        .init(id: "peacock", name: "Peacock",
              aliases: ["peacock"]),
        .init(id: "shahid", name: "شاهد",
              aliases: ["shahid", "شاهد"]),
        .init(id: "osn", name: "OSN+",
              aliases: ["osn", "أو إس إن"]),
        .init(id: "starz", name: "STARZ",
              aliases: ["starz"]),
        .init(id: "showtime", name: "Showtime",
              aliases: ["showtime"]),
        .init(id: "amc", name: "AMC+",
              aliases: ["amc"]),
        .init(id: "crunchyroll", name: "Crunchyroll",
              aliases: ["crunchyroll"]),
    ]

    /// Platforms named in a catalog title/id or an extra
    /// option. Short aliases (max/osn/amc/hbo) must match a
    /// whole token so "imax"/"maximum" never read as Max.
    private static func platformIDs(
        inCatalogText text: String) -> Set<String> {
        let haystack = text.lowercased()
        let tokens = Set(haystack.split(
            whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init))
        var result = Set<String>()
        for def in platformDefs {
            for alias in def.aliases {
                let matched = alias.count <= 3
                    ? tokens.contains(alias)
                    : haystack.contains(alias)
                if matched {
                    result.insert(def.id)
                    break
                }
            }
        }
        return result
    }

    private func platformCollections(
        from pool: [PoolItem]) -> [PlatformCollection] {
        var seriesByPlatform: [String: [MetaPreview]] = [:]
        var moviesByPlatform: [String: [MetaPreview]] = [:]
        func ingest(_ item: MetaPreview,
                    platformID: String) {
            guard !Self.isUtilityEntry(item) else { return }
            switch item.type.lowercased() {
            case "series", "tv", "show":
                seriesByPlatform[platformID, default: []]
                    .append(item)
            case "movie", "film":
                moviesByPlatform[platformID, default: []]
                    .append(item)
            default:
                break
            }
        }
        for entry in pool {
            for platformID in entry.platformIDs {
                ingest(entry.item, platformID: platformID)
            }
        }
        for (platformID, items) in platformExtraItems {
            for item in items {
                ingest(item, platformID: platformID)
            }
        }
        func cleaned(_ items: [MetaPreview])
            -> [MetaPreview] {
            var seen = Set<String>()
            return Array(store.kidsFiltered(items).filter {
                seen.insert(
                    "\($0.type.lowercased())|\($0.id)")
                    .inserted
            }.prefix(60))
        }
        let detected = Self.platformDefs.compactMap {
            def -> PlatformCollection? in
            let series = cleaned(
                seriesByPlatform[def.id] ?? [])
            let movies = cleaned(
                moviesByPlatform[def.id] ?? [])
            guard !series.isEmpty || !movies.isEmpty
            else { return nil }
            return PlatformCollection(
                id: def.id, name: def.name,
                series: series, movies: movies,
                detected: true)
        }.sorted {
            if $0.series.count != $1.series.count {
                return $0.series.count > $1.series.count
            }
            return $0.movies.count > $1.movies.count
        }
        if !detected.isEmpty { return detected }
        // Honest fallback, only once real catalog content
        // exists (an empty Home shows its empty state, not
        // a row of platform logos over nothing).
        guard !pool.isEmpty else { return [] }
        let fallbackIDs = ["netflix", "max", "apple",
                           "disney", "prime", "shahid",
                           "osn", "paramount"]
        return Self.platformDefs
            .filter { fallbackIDs.contains($0.id) }
            .map {
                PlatformCollection(
                    id: $0.id, name: $0.name,
                    series: [], movies: [], detected: false)
            }
    }

    private var visibleRows: [HomeRowConfig] {
        // Cached (see cachedVisibleRows); compute directly
        // only before the first refresh so early callers
        // (first body/task) still see real rows.
        visibleRowsCacheReady
            ? cachedVisibleRows : computeVisibleRows()
    }

    private func computeVisibleRows() -> [HomeRowConfig] {
        var rows = store.settings.homeRows.filter { !$0.isHidden }
        // Existing installs may lack the smart rows; append missing
        // ones when their toggles are on. `existing` must be
        // read from ALL configured rows, hidden included:
        // reading it from the visible subset re-appended a
        // hidden Continue Watching / smart row as a fresh
        // visible built-in, so hiding it never stuck.
        let existing = Set(store.settings.homeRows.map(\.id))
        for builtIn in HomeRowConfig.builtIns()
        where (builtIn.id.hasPrefix("row.smart.")
               || builtIn.kind == .continueWatching)
            && !existing.contains(builtIn.id) {
            // Continue Watching included: an old install whose
            // saved rows predate it still gets the row (a
            // hidden row keeps its config, so hiding sticks).
            rows.append(builtIn)
        }
        // Catalog rows for add-ons that never got a row config
        // (account sync / old settings) — additive, never replacing
        // the user's configured order; hidden rows stay hidden
        // because they still have a config (see AppStore).
        let synthesized = store.synthesizedCatalogRows()
        if !synthesized.isEmpty {
            if let continueIndex = rows.firstIndex(
                where: { $0.kind == .continueWatching }) {
                rows.insert(contentsOf: synthesized,
                            at: continueIndex + 1)
            } else {
                rows.insert(contentsOf: synthesized, at: 0)
            }
        }
        // Fallback catalog rows (rebuilt from add-ons when the
        // configured rows produced nothing) join after the
        // configured/synthesized ones, de-duplicated by id.
        // Hidden configured rows stay hidden here too: a
        // fallback row with a hidden row's id (custom catalog
        // row the user hid) must not resurrect it.
        let knownIDs = Set(rows.map(\.id))
            .union(store.settings.homeRows
                .filter { $0.isHidden }.map(\.id))
        rows.append(contentsOf: fallbackCatalogRows.filter {
            !knownIDs.contains($0.id)
        })
        let filtered = rows.filter { row in
            switch row.kind {
            case .smartTopRated:
                return store.settings.showSmartTopRatedRow
            case .smartUnwatched:
                return store.settings.showSmartUnwatchedRow
            case .smartNewThisWeek:
                return store.settings.showSmartNewThisWeekRow
            default:
                return true
            }
        }
        // Continue Watching stays first, like Origin's board.
        return filtered.sorted {
            ($0.kind == .continueWatching ? 0 : 1)
                < ($1.kind == .continueWatching ? 0 : 1)
        }
    }

    /// Banner candidates: round-robin across the loaded
    /// catalog rows (+ Trakt recommendations), STRICTLY
    /// filtered — a banner title must be a real movie/series
    /// with a real backdrop (not the poster reused) and a
    /// real synopsis. Utility/junk catalog entries from
    /// add-ons («Delete all files», clear-cache, configure…)
    /// never reach the banner. Synopsis in the UI language
    /// is preferred: Arabic descriptions first in Arabic UI
    /// (English first otherwise), stable within each group.
    private var heroCandidates: [MetaPreview] {
        cachedHeroCandidates
    }

    private func refreshHeroCandidates() {
        let fresh = computeHeroCandidates()
        // Full compare, not ids only: same ids with richer
        // artwork/synopsis (or a type change under one id)
        // must reach the banner instead of staying stale.
        guard fresh != cachedHeroCandidates else { return }
        // Keep showing the same title across a catalog
        // refresh: swapping the banner (and its focusable
        // link identity) under the cursor dropped focus to
        // nil intermittently while rows were still loading.
        let currentID = displayedHero?.typeScopedID
        cachedHeroCandidates = fresh
        if let currentID,
           let index = fresh.firstIndex(where: {
               $0.typeScopedID == currentID
           }) {
            heroIndex = index
        } else if heroIndex >= fresh.count {
            heroIndex = 0
        }
    }

    private func computeHeroCandidates() -> [MetaPreview] {
        var seen = Set<String>()
        var picked: [MetaPreview] = []
        let catalogRows = visibleRows.filter { $0.kind == .catalog }
        let maxDepth = catalogRows
            .map { rowItems[$0.id]?.count ?? 0 }.max() ?? 0
        for depth in 0..<maxDepth {
            for row in catalogRows {
                guard let items = rowItems[row.id],
                      depth < items.count else { continue }
                let item = items[depth]
                guard Self.isBannerWorthy(item),
                      seen.insert(item.typeScopedID).inserted
                else { continue }
                picked.append(item)
                if picked.count >= 16 { break }
            }
            if picked.count >= 16 { break }
        }
        for item in recommendations
        where Self.isBannerWorthy(item)
            && seen.insert(item.typeScopedID).inserted {
            picked.append(item)
        }
        let wantsArabic =
            store.settings.language == .arabic
        let ordered = picked.enumerated().sorted { a, b in
            let aPreferred = Self.hasArabic(a.element.description)
                == wantsArabic
            let bPreferred = Self.hasArabic(b.element.description)
                == wantsArabic
            if aPreferred != bPreferred { return aPreferred }
            return a.offset < b.offset
        }.map(\.element)
        return Array(store.kidsFiltered(ordered).prefix(8))
    }

    /// Real title, real backdrop, real synopsis — and not a
    /// utility entry an add-on injected into its catalog.
    private static func isBannerWorthy(_ item: MetaPreview) -> Bool {
        // Every movie/series spelling the pool accepts;
        // requiring exactly "movie"/"series" silently
        // excluded film/tv/show catalogs from the banner.
        let type = item.type.lowercased()
        guard ["movie", "film", "series", "tv", "show"]
            .contains(type) else {
            return false
        }
        guard !item.isAnimeLike else { return false }
        // Real backdrop: present, web URL, and not simply the
        // poster art reused as a background.
        guard let background = item.background?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              background.hasPrefix("http"),
              background != item.poster
        else { return false }
        // Real synopsis, not a stub or the title repeated.
        guard let description = item.description?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              description.count >= 30,
              description.lowercased() != item.name.lowercased()
        else { return false }
        return !isUtilityEntry(item)
    }

    /// Utility/junk entries («Delete all files» and kin)
    /// injected into catalogs: matched against name + id,
    /// English and Arabic. Never banner, row, or platform
    /// material.
    private static func isUtilityEntry(
        _ item: MetaPreview) -> Bool {
        let haystack = (item.name + " " + item.id).lowercased()
        let utilityMarkers = [
            "delete", "remove all", "clear cache", "clear all",
            "all files", "configure", "configuration",
            "settings", "login", "log in", "sign in", "logout",
            "install", "uninstall", "refresh", "reset",
            "حذف", "مسح", "إعدادات", "اعدادات", "تسجيل الدخول",
            "تحديث الإضافة", "كل الملفات",
        ]
        return utilityMarkers.contains { haystack.contains($0) }
    }

    private static func hasArabic(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.unicodeScalars.contains {
            $0.value >= 0x0600 && $0.value <= 0x06FF
        }
    }

    private var displayedHero: MetaPreview? {
        guard store.settings.showHeroBanner else { return nil }
        let candidates = heroCandidates
        guard !candidates.isEmpty else { return nil }
        return candidates[heroIndex % candidates.count]
    }

    /// Rotation runs only while focus is OUTSIDE Home content
    /// (nav pill / just launched): the banner never changes
    /// under the cursor, and resting on it previews its
    /// trailer instead. Manual left/right always works.
    private var rotationPaused: Bool {
        focusBlocked || deferHeavyLoad
            || focus != nil || previewTrailer != nil
            || heroCandidates.count < 2
            || !store.settings.showHeroBanner
    }

    /// Changes whenever My List / continue-watching / profile
    /// change, so local rows refresh without refetching
    /// catalogs. Identity + progress, not just counts: the
    /// old count-only signature missed a swapped title, a
    /// progress update at the same count (Trakt/Infuse pull),
    /// and collection contents changing in place.
    private var localRowsSignature: String {
        let profile = store.activeProfile
        var hasher = Hasher()
        hasher.combine(store.activeProfileID)
        hasher.combine(profile.isKidsProfile)
        for item in profile.continueItems {
            hasher.combine(item.type)
            hasher.combine(item.metaID)
            hasher.combine(Int(item.progress * 1000))
            hasher.combine(Int(item.updatedAt))
        }
        for item in profile.library {
            hasher.combine(item.type)
            hasher.combine(item.metaID)
            hasher.combine(Int(
                (profile.progress[item.metaID] ?? 0) * 1000))
        }
        for item in profile.watchlist {
            hasher.combine(item.type)
            hasher.combine(item.metaID)
        }
        for collection in profile.collections {
            hasher.combine(collection.id)
            hasher.combine(collection.name)
            for item in collection.items {
                hasher.combine(item.type)
                hasher.combine(item.metaID)
            }
        }
        return String(hasher.finalize())
    }

    /// Reload catalogs when add-ons are added/removed/ENABLED
    /// or DISABLED (the old signature only watched manifest
    /// URLs, so toggling an add-on never regenerated Home
    /// rows), when the row configuration changes, on profile
    /// switch, and on explicit retry. Catalog descriptors and
    /// row targets are included: a manifest refresh changing
    /// catalog ids/extras at the same count, or a row retargeted
    /// to another catalog under the same row id, used to leave
    /// stale rows loaded.
    private var catalogLoadSignature: String {
        var hasher = Hasher()
        for addon in store.addons {
            hasher.combine(addon.manifestURL)
            hasher.combine(addon.isEnabled)
            hasher.combine(addon.manifest.id)
            hasher.combine(addon.manifest.name)
            for catalog in addon.manifest.catalogs ?? [] {
                hasher.combine(catalog.type)
                hasher.combine(catalog.id)
                hasher.combine(catalog.name ?? "")
                for extra in catalog.extra ?? [] {
                    hasher.combine(extra.name)
                    hasher.combine(extra.isRequired ?? false)
                    for option in extra.options ?? [] {
                        hasher.combine(option)
                    }
                }
            }
        }
        hasher.combine(store.activeProfileID)
        hasher.combine(reloadToken)
        // Language: catalogs are fetched in the UI language,
        // so switching it must refetch. Kids flag/limit:
        // toggling kids on the same profile must refilter.
        hasher.combine(store.settings.language.rawValue)
        hasher.combine(store.activeProfile.isKidsProfile)
        hasher.combine(store.settings.kidsMaxCertification.rawValue)
        hasher.combine(deferHeavyLoad)
        hasher.combine(store.settings.showSmartTopRatedRow)
        hasher.combine(store.settings.showSmartUnwatchedRow)
        hasher.combine(store.settings.showSmartNewThisWeekRow)
        for row in store.settings.homeRows {
            hasher.combine(row.id)
            hasher.combine(row.isHidden)
            hasher.combine(row.kind.rawValue)
            hasher.combine(row.title)
            hasher.combine(row.addonManifestURL ?? "")
            hasher.combine(row.catalogType ?? "")
            hasher.combine(row.catalogID ?? "")
            hasher.combine(row.collectionID ?? "")
        }
        return String(hasher.finalize())
    }

    var body: some View {
        // Resolve once per body pass from caches; body runs
        // on every focus move, so nothing here may scan.
        let continueRow = self.continueRow
        let displayRows = self.displayRows
        let platformCollections = self.platformCollections
        let hero = displayedHero
        return Group {
            if store.enabledAddons.isEmpty {
                onboardingCard
                    .padding(.leading, leadingChromeInset)
                    .padding(.top, 60)
                    .padding(.bottom, 60)
            } else {
                ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 36) {
                        if let hero {
                            heroBanner(hero)
                                .zIndex(0)
                        }
                        if displayRows.isEmpty
                            && continueRow == nil
                            && platformCollections.isEmpty {
                            // No rows yet (loading) or none at
                            // all: Tonight stays reachable at
                            // the top instead of vanishing.
                            tonightButton
                        }
                        // أكمل المشاهدة, above rows 1-8: it
                        // takes the banner-overlap slot (title
                        // y=740, posters ~y=824 over the
                        // extended, bottom-faded banner art),
                        // rows 1-7 follow below it. Omitted
                        // entirely when nothing is in progress.
                        if let continueRow {
                            HomePosterRow(
                                rowID: continueRow.id,
                                title: continueRow.title,
                                items: continueRow.items,
                                progressByItemID:
                                    continueProgress,
                                focus: $focus)
                            .id(continueRow.id)
                            .zIndex(1)
                        }
                        // Rows 1-7, fixed order, below أكمل
                        // المشاهدة when present. The first
                        // row sits at its natural layout
                        // position over the banner artwork,
                        // which overflows its 704-tall
                        // container behind it — no negative
                        // padding, so the LazyVStack always
                        // materializes the row banner-down
                        // targets (the intermittent stuck
                        // banner).
                        ForEach(displayRows) { row in
                            HomePosterRow(
                                rowID: row.id,
                                title: row.title,
                                items: row.items,
                                ranked: row.ranked,
                                focus: $focus)
                            .id(row.id)
                            .zIndex(1)
                        }
                        // Row 8: streaming-platform
                        // collections.
                        if !platformCollections.isEmpty {
                            platformRow
                                .zIndex(1)
                        }
                        if !displayRows.isEmpty
                            || continueRow != nil
                            || !platformCollections.isEmpty {
                            // Below row 8, never between the
                            // banner and the first posters:
                            // banner-down goes straight to
                            // the first poster, and the 1-8
                            // order stays uninterrupted.
                            tonightButton
                        }
                        if let loadError, displayRows.isEmpty,
                           continueRow == nil,
                           platformCollections.isEmpty {
                            Text(loadError)
                                .font(WamdaTypography.font(
                                    store.settings, size: 27))
                                .foregroundColor(.red)
                                .lineLimit(3)
                                .padding(.leading,
                                         90 + leadingChromeInset)
                                .padding(.trailing, 90)
                        }
                        if isLoadingCatalogs && rowItems.isEmpty {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 60)
                        } else if catalogsLoadedOnce
                            && displayRows.isEmpty
                            && continueRow == nil
                            && platformCollections.isEmpty
                            && recommendations.isEmpty {
                            emptyCatalogState
                        }
                    }
                    // No banner (loading / banner off / no
                    // worthy candidate): keep Tonight and the
                    // rows clear of the top chrome (60 margin
                    // + 76 bar + 32 gap; beside the sidebar
                    // only the 60 top margin applies).
                    .padding(.top, hero == nil
                             ? noHeroTopPadding : 0)
                    .padding(.bottom, 60)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Scroll offset for the chrome fade:
                    // content minY goes negative as Home
                    // scrolls past the banner.
                    .background(GeometryReader { geo in
                        // Quantized to the fade thresholds:
                        // the raw offset changed the
                        // preference (and re-ran the chrome
                        // update) on every scroll frame.
                        let minY = geo.frame(
                            in: .named("wamdaHomeScroll")).minY
                        Color.clear.preference(
                            key: HomeScrollOffsetKey.self,
                            value: minY < -520 ? -521
                                : (minY > -300 ? 0 : -400))
                    })
                }
                .coordinateSpace(name: "wamdaHomeScroll")
                .onPreferenceChange(HomeScrollOffsetKey.self) {
                    updateChromeFaded(scrollOffset: $0)
                }
                // Banner artwork runs edge-to-edge under the
                // chrome; rows/text carry their own insets.
                .ignoresSafeArea()
                .onChange(of: scrollToRowToken) { _, _ in
                    // Banner-down retry: materialize the
                    // first row before re-assigning focus.
                    if let scrollToRowID {
                        withAnimation(.easeOut(duration: 0.25)) {
                            scrollProxy.scrollTo(
                                scrollToRowID, anchor: .top)
                        }
                    }
                }
                }
            }
        }
        .task(id: catalogLoadSignature) {
            refreshVisibleRows()
            loadLocalRows()
            guard !deferHeavyLoad else { return }
            await loadCatalogRows()
        }
        .task(id: localRowsSignature) {
            loadLocalRows()
        }
        .task(id: "\(rotationPaused)|\(heroManualToken)") {
            // Rotate the hero every ~6 seconds while focus is
            // outside Home content; the task restarts whenever
            // focus enters/leaves or a manual move resets it.
            guard !rotationPaused else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.8)) {
                    heroIndex += 1
                }
            }
        }
        .task(id: deferHeavyLoad) {
            guard !deferHeavyLoad else { return }
            // Refresh Trakt progress (incl. Infuse) when entering Home;
            // throttled inside TraktService.
            await store.trakt.pullSync()
            loadLocalRows()
            await loadRecommendations()
        }
        .onAppear {
            homeVisible = true
            refreshRowsNow()
            // Detail-return restore: land back on the exact
            // poster/banner that was opened (focus scrolls
            // the page and the row back to it). Once only —
            // ordinary appears never move focus.
            if awaitingReturn {
                awaitingReturn = false
                if let target = validatedRestoreTarget() {
                    focus = target
                    // Same dropped-assignment hazard as the
                    // launch claim (pop transition settling):
                    // re-assert once if focus fell to nil,
                    // never if the user already moved it.
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.3) {
                        // Never yank focus back from chrome
                        // or the launch picker if they claimed
                        // it during the pop transition.
                        if focus == nil, homeVisible,
                           !chromeOwnsFocus, !focusBlocked {
                            focus = validatedRestoreTarget()
                                ?? target
                        }
                    }
                }
            }
            // Returning to Home with add-ons installed but no
            // catalog content (item 18): regenerate the rows
            // instead of sitting on the empty message forever.
            // Throttled so detail-page returns don't refetch.
            if catalogsLoadedOnce, !store.enabledAddons.isEmpty,
               !isLoadingCatalogs,
               visibleRows.contains(where: {
                   $0.kind == .catalog
                       && (rowItems[$0.id] ?? []).isEmpty
               }),
               Date().timeIntervalSince(lastCatalogAttempt) > 30 {
                reloadToken += 1
            }
            claimInitialFocusIfNeeded()
        }
        .onChange(of: rowItems) { oldItems, newItems in
            // Local-row writes (Continue/My List) do not
            // change the catalog pool; only catalog arrivals
            // schedule the (debounced) recompute.
            let catalogIDs = Set(visibleRows
                .filter { $0.kind == .catalog }.map(\.id))
            let catalogChanged = catalogIDs.contains {
                oldItems[$0] != newItems[$0]
            }
            if catalogChanged {
                scheduleCuratedRefresh()
            } else {
                refreshContinueCache()
            }
        }
        .onChange(of: recommendations) { _, _ in
            scheduleCuratedRefresh()
        }
        .onChange(of: platformExtraItems) { _, _ in
            scheduleCuratedRefresh()
        }
        .onChange(of: store.settings.language) { _, _ in
            refreshRowsNow()
            // Recommendations are language-resolved too.
            recommendations = []
            recommendationsLoaded = false
            recommendationsGeneration += 1
            Task { await loadRecommendations() }
        }
        .onChange(of: store.enabledAddons.isEmpty) { _, empty in
            refreshVisibleRows()
            if empty {
                // Last add-on disabled/removed: onboarding is
                // the only focusable stop; claim it instead
                // of leaving focus on a vanished poster.
                curatedRefreshTask?.cancel()
                cachedDisplayRows = []
                cachedPlatforms = []
                cachedHeroCandidates = []
                refreshContinueCache()
                if homeVisible, !focusBlocked,
                   !chromeOwnsFocus {
                    focus = .onboarding
                }
            }
        }
        .onChange(of: store.activeProfileID) { _, _ in
            // Refilter NOW, not when refetches land: banner,
            // curated/platform rows, continue row and
            // recommendations were built for the previous
            // profile (adult banner/rows sat over a kids
            // profile until catalogs returned).
            heroIndex = 0
            recommendations = []
            recommendationsLoaded = false
            recommendationsGeneration += 1
            platformExtraItems = [:]
            selectedPlatform = nil
            showTonight = false
            loadLocalRows()
            refreshRowsNow()
            if let lastHomeFocus,
               validatedRestoreTarget() == nil {
                self.lastHomeFocus = nil
            }
            // New profile gets its own recommendations; the
            // old in-flight load is generation-superseded.
            Task { await loadRecommendations() }
        }
        .onChange(of: store.activeProfile.isKidsProfile) { _, _ in
            loadLocalRows()
            refreshRowsNow()
        }
        .onChange(of: store.settings.kidsMaxCertification) { _, _ in
            refreshRowsNow()
        }
        .onDisappear {
            // Pushed page (or section switch, which destroys
            // this view anyway): remember where focus was.
            homeVisible = false
            awaitingReturn = lastHomeFocus != nil
            // The detail page / next section gets its chrome
            // back; returning to a deep Home row re-fades it
            // via the focus/scroll reports.
            chromeFaded = false
            stopPreview()
        }
        .onChange(of: focus) { _, newFocus in
            if let newFocus {
                let wasChromeOwned = chromeOwnsFocus
                chromeOwnsFocus = false
                lastHomeFocus = newFocus
                // Only resign chrome on the handoff, not every
                // arrow: repeated posts could eat a left press.
                if wasChromeOwned {
                    NotificationCenter.default.post(
                        name: .wamdaHomeClaimedFocus, object: nil)
                }
                updateChromeFaded(for: newFocus)
            } else {
                scheduleFocusWatchdog()
            }
            if newFocus == .banner {
                // Resting on the banner previews its trailer.
                if let hero = displayedHero {
                    schedulePreview(for: hero)
                }
            } else {
                stopPreview()
            }
        }
        .onChange(of: displayedHero?.typeScopedID) { _, _ in
            claimInitialFocusIfNeeded()
        }
        .onChange(of: catalogsLoadedOnce) { _, _ in
            claimInitialFocusIfNeeded()
        }
        .onChange(of: displayRows.count) { _, _ in
            claimInitialFocusIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaResignHomeFocus)) { _ in
            // Chrome / launch picker took focus. Marking
            // chrome as the owner keeps the focus-loss
            // watchdog from yanking focus back into Home.
            chromeOwnsFocus = true
            if focus != nil {
                focus = nil
            }
        }
        .onChange(of: focusBlocked) { _, blocked in
            if !blocked {
                claimInitialFocusIfNeeded()
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaFocusHomeBanner)) { _ in
            // Splash finished on Home: banner focus now, or
            // as soon as a banner/row target loads.
            pendingForcedFocus = true
            claimInitialFocusIfNeeded()
        }
        .sheet(isPresented: $showTonight) {
            TonightView().environmentObject(store)
        }
        .onChange(of: showTonight) { _, shown in
            // Sheet dismissal can drop focus to nil; land
            // back on Tonight instead of stranding arrows.
            if !shown, focus == nil, homeVisible,
               !chromeOwnsFocus {
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.25) {
                    if focus == nil, homeVisible,
                       !chromeOwnsFocus, !focusBlocked {
                        focus = .tonight
                    }
                }
            }
        }
        .sheet(item: $selectedPlatform) { platform in
            PlatformSeriesSheet(platform: platform)
                .environmentObject(store)
        }
        .onChange(of: selectedPlatform?.id) { _, platformID in
            if platformID == nil, focus == nil, homeVisible,
               !chromeOwnsFocus,
               let lastHomeFocus,
               case .platform = lastHomeFocus {
                let target = lastHomeFocus
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.25) {
                    if focus == nil, homeVisible,
                       !chromeOwnsFocus, !focusBlocked {
                        focus = validatedRestoreTarget()
                            ?? target
                    }
                }
            }
        }
    }

    /// Add-ons exist but no catalog content arrived (item 18):
    /// say so AND offer a focusable retry that rebuilds the
    /// rows from the enabled add-ons, plus a jump to add-on
    /// management. Snowy-glass focus, like everywhere on Home.
    private var emptyCatalogState: some View {
        VStack(alignment: .leading, spacing: 28) {
            Text(store.tr(
                "ما وصل محتوى من إضافاتك بعد. تأكد أن الإضافة مفعّلة، أو جرّب تحديثها من قسم الإضافات.",
                "No content arrived from your add-ons yet. Check the add-on is enabled, or refresh it in the Add-ons section."))
                .font(WamdaTypography.font(
                    store.settings, size: 28))
                .foregroundColor(store.palette.secondaryText)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 24) {
                Button {
                    reloadToken += 1
                } label: {
                    Label(store.tr("إعادة المحاولة", "Retry"),
                          systemImage: "arrow.clockwise")
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .bold))
                        .foregroundColor(
                            store.palette.primaryText)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 34)
                        .padding(.vertical, 16)
                        .background(store.palette.surface)
                        .cornerRadius(16)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.06))
                .focused($focus, equals: .retry)
                Button {
                    store.requestedSettingsSection = "addons"
                    store.requestedAppSection = "settings"
                } label: {
                    Label(store.tr("قسم الإضافات", "Add-ons"),
                          systemImage:
                            "puzzlepiece.extension.fill")
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .bold))
                        .foregroundColor(
                            store.palette.primaryText)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 34)
                        .padding(.vertical, 16)
                        .background(store.palette.surface)
                        .cornerRadius(16)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.06))
                .focused($focus, equals: .emptyAddons)
                Spacer(minLength: 0)
            }
        }
        .padding(.leading, 90 + leadingChromeInset)
        .padding(.trailing, 90)
    }

    /// Row 8: streaming-platform collections. Animated
    /// tiles (moving poster artwork + shine, paused under
    /// Reduce Motion); the row itself focus-scrolls natively
    /// like every Home row, so tiles never slide out from
    /// under the cursor. Pressing a tile opens that
    /// platform's series (PlatformSeriesSheet), or the
    /// honest no-data explanation for fallback tiles.
    private var platformRow: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(store.tr("مجموعات المنصات",
                          "Streaming Collections"))
                .font(WamdaTypography.font(
                    store.settings,
                    size: WamdaMetrics.rowTitleSize,
                    weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .shadow(color: .black.opacity(0.45),
                        radius: 8, y: 2)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 90 + leadingChromeInset)
                .padding(.trailing, 90)
                .frame(maxWidth: .infinity,
                       alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 32) {
                    ForEach(platformCollections) { platform in
                        Button {
                            selectedPlatform = platform
                        } label: {
                            PlatformTile(platform: platform)
                        }
                        .buttonStyle(
                            WamdaScaleFocusButtonStyle(
                                scale: 1.05,
                                glassBorder: false))
                        .focused($focus, equals: .platform(
                            id: platform.id))
                        .accessibilityLabel(platform.name)
                    }
                }
                .padding(.leading, 90
                         + (store.settings.language
                                .layoutDirection
                                == .rightToLeft
                            ? 0 : leadingChromeInset))
                .padding(.trailing, 90
                         + (store.settings.language
                                .layoutDirection
                                == .rightToLeft
                            ? leadingChromeInset : 0))
                .padding(.vertical, 18)
            }
            .environment(\.layoutDirection, .leftToRight)
            .frame(maxWidth: .infinity)
            .focusSection()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// «وش أشوف الليلة؟» — centered frosted-glass pill, same
    /// glass material as the nav pill/clock. Focus adds
    /// the snowy-glass border/glow + scale (item 8).
    private var tonightButton: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            Button {
                showTonight = true
            } label: {
                Label(store.tr("وش أشوف الليلة؟", "What Tonight?"),
                      systemImage: "moon.stars.fill")
                    .font(WamdaTypography.font(
                        store.settings, size: 30, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 38)
                    .padding(.vertical, 18)
                    .background(
                        Capsule(style: .continuous)
                            .fill(.ultraThinMaterial))
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(0.55),
                                        Color.white.opacity(0.18)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing),
                                lineWidth: 1.5))
                    .shadow(color: .black.opacity(0.35),
                            radius: 14, y: 4)
            }
            .buttonStyle(WamdaScaleFocusButtonStyle(
                scale: 1.07, cornerRadius: 999))
            .focused($focus, equals: .tonight)
            Spacer(minLength: 0)
        }
        .padding(.leading, leadingChromeInset)
        .padding(.horizontal, 90)
    }

    /// Full-screen banner. Two layers, deliberately separate:
    ///   * Artwork layer (non-focusable): backdrop + trailer +
    ///     gradient filling the whole first screen and
    ///     extending DOWNWARD past it (1320 tall) BEHIND the
    ///     first poster row (أكمل المشاهدة when present, else
    ///     row 1), gradient-fading out at its bottom edge
    ///     into the page background. Never cut, never a
    ///     focus trap.
    ///   * Link layer: title/meta/synopsis/details in the top
    ///     720pt, ONE focusable link. Select opens the title,
    ///     left/right switches banner title, up hands focus
    ///     to the nav pill, down to the first poster. Its
    ///     frame stops above the poster row, so native focus
    ///     geometry (poster-up -> banner, nav-down -> banner)
    ///     stays unambiguous. Long-press toggles قائمتي.
    /// Focus scales the info block only — artwork stays put,
    /// no outline anywhere.
    private func heroBanner(_ meta: MetaPreview) -> some View {
        ZStack(alignment: .topLeading) {
            ZStack {
                PosterImage(urlString: meta.background,
                            title: meta.name, kind: .backdrop,
                            fallbackURLString: meta.poster,
                            qualityOverride: .uhd4k,
                            maxPixelSize: 2560)
                    .frame(maxWidth: .infinity)
                    .frame(height: 1320)
                    .id(meta.typeScopedID)
                    .transition(.opacity)
                if previewItem?.typeScopedID
                    == meta.typeScopedID,
                   let trailer = previewTrailer,
                   let url = trailer.url.flatMap(URL.init(string:)) {
                    TrailerPreviewView(url: url,
                                       headers: trailer.requestHeaders)
                        .frame(maxWidth: .infinity)
                        .frame(height: 1320)
                        .transition(.opacity)
                }
                // Readability gradient: clear at the top (art
                // shows under the glass nav), deepening over
                // the info block (ends ~y=720, the 0.55 stop)
                // and the overlapping first row, ending fully
                // in the THEME background at the extended
                // bottom edge.
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: Color.black.opacity(0.20),
                              location: 0.30),
                        .init(color: store.palette.background
                                .opacity(0.72), location: 0.55),
                        .init(color: store.palette.background
                                .opacity(0.92), location: 0.78),
                        .init(color: store.palette.background,
                              location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom)
                    .frame(height: 1320)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 1320)
            // Gradient fade at the bottom edge: the whole
            // artwork layer (backdrop + trailer + gradient)
            // dissolves into whatever page background is
            // behind it over its last ~370pt, so the
            // extension behind the first rows melts away
            // instead of ending in a visible seam (the page
            // background is a theme gradient, not exactly
            // palette.background, so fading to transparent
            // is the only seamless end in every theme).
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .white, location: 0),
                        .init(color: .white, location: 0.72),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom))
            .allowsHitTesting(false)
            .animation(.easeInOut(duration: 0.8),
                       value: meta.typeScopedID)
            // Artwork is 1320 tall inside a 704-tall stack
            // slot: it overflows, unclipped, behind the
            // first poster row(s) (which therefore sit at
            // their natural layout position and always
            // materialize — see the header note).

            NavigationLink(value: meta) {
                heroInfo(meta)
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity,
                           alignment: .bottomLeading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WamdaScaleFocusButtonStyle(
                scale: 1.0, glassBorder: false))
            // Focusable frame BELOW the nav bar (60 margin +
            // 76 bar + gap) and clear of the overlay sidebar:
            // the old full-width frame starting at y=0
            // overlapped the nav pill, so Right from
            // الرئيسية hit the banner instead of قائمتي and
            // the indicator never moved. Artwork above stays
            // full-screen; only the focus frame shrinks.
            // Bottom edge unchanged (148 + 572 = 720), so
            // poster-up / banner-down geometry is as before.
            .frame(height: 608)
            .padding(.top, 112)
            .padding(.leading, leadingChromeInset)
            .focused($focus, equals: .banner)
            .onMoveCommand { direction in
                handleHeroMove(direction)
            }
            .contextMenu {
                Button {
                    store.toggleMyList(MediaCollection.Item(
                        metaID: meta.id, type: meta.type,
                        name: meta.name, poster: meta.poster,
                        year: meta.year?.value,
                        rating: meta.imdbRating?.value))
                    loadLocalRows()
                } label: {
                    Label(
                        store.isInMyList(metaID: meta.id)
                            ? store.tr("إزالة من قائمتي",
                                       "Remove from My List")
                            : store.tr("أضف لقائمتي",
                                       "Add to My List"),
                        systemImage: store.isInMyList(metaID: meta.id)
                            ? "bookmark.slash" : "bookmark")
                }
            }
            .accessibilityLabel(meta.name)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 704)
    }

    /// Banner title / meta / synopsis / actions, ending above
    /// the overlapping first row. Approved layout: title +
    /// synopsis on the RIGHT (leading edge in Arabic RTL;
    /// every text block is leading-aligned at full width so
    /// nothing drifts to the centre/left). Scales slightly
    /// on focus; the Details pill turns snowy glass.
    private func heroInfo(_ meta: MetaPreview) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(meta.name)
                .font(WamdaTypography.displayFont(
                    store.settings, size: 76, weight: .bold))
                .foregroundColor(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: 1240, alignment: .leading)
            HStack(spacing: 14) {
                Text(["series", "tv", "show"]
                        .contains(meta.type.lowercased())
                     ? store.tr("مسلسل", "Series")
                     : store.tr("فيلم", "Movie"))
                if let year = meta.displayYear {
                    Text("• " + year)
                }
                if let runtime = meta.runtime {
                    Text("• " + runtime)
                }
                if let genres = meta.genres, !genres.isEmpty {
                    Text("• " + genres.prefix(3)
                        .joined(separator: "، "))
                        .lineLimit(1)
                }
            }
            .font(WamdaTypography.font(
                store.settings, size: 28, weight: .semibold))
            .foregroundColor(.white.opacity(0.92))
            .lineLimit(1)
            .frame(maxWidth: 1240, alignment: .leading)
            if let rating = meta.imdbRating {
                RatingsChipsRow(ratings: [TitleRating(
                    source: .imdb,
                    display: String(format: "%.1f/10",
                                    rating.value))])
            }
            if let description = meta.description?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !description.isEmpty {
                Text(description)
                    .font(WamdaTypography.font(
                        store.settings, size: 28))
                    .lineLimit(4)
                    .foregroundColor(Color.white.opacity(0.88))
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: 1080, alignment: .leading)
            }
            HStack(spacing: 24) {
                Label(store.tr("التفاصيل والتشغيل",
                               "Details & Play"),
                      systemImage: "play.fill")
                    .font(WamdaTypography.font(
                        store.settings, size: 31, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 38)
                    .padding(.vertical, 18)
                    .background(
                        Capsule(style: .continuous)
                            .fill(focus == .banner
                                  ? AnyShapeStyle(
                                      store.palette.focusFillColor)
                                  : AnyShapeStyle(
                                      Material.ultraThinMaterial)))
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(
                                            focus == .banner
                                                ? 0.95 : 0.55),
                                        store.palette.focusRingColor
                                            .opacity(focus == .banner
                                                ? 0.85 : 0.18)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing),
                                lineWidth: focus == .banner
                                    ? 2.5 : 1.5))
                    .shadow(color: focus == .banner
                            ? Color.white.opacity(0.35)
                            : .clear,
                            radius: 14, y: 3)
                if store.isInMyList(metaID: meta.id) {
                    Label(store.tr("في قائمتي", "In My List"),
                          systemImage: "bookmark.fill")
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .semibold))
                        .foregroundColor(
                            Color.white.opacity(0.9))
                        .lineLimit(1)
                        .fixedSize()
                }
                Spacer(minLength: 0)
                bannerIndicator
            }
            .padding(.top, 8)
        }
        // Leading chrome inset is already on the link frame
        // itself; adding it here too would double-shift the
        // title past the sidebar.
        .padding(.leading, 90)
        .padding(.trailing, 90)
        .padding(.bottom, 36)
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .id(meta.typeScopedID)
        .transition(.opacity)
        .scaleEffect(focus == .banner ? 1.02 : 1.0,
                     anchor: .bottomLeading)
        .animation(.easeOut(duration: 0.2), value: focus)
        .animation(.easeInOut(duration: 0.8),
                   value: meta.typeScopedID)
    }

    /// Banner position indicator (choice 2): a small frosted
    /// glass capsule with tiny dots inside, the active dot
    /// elongated. Same glass material as the nav pill/clock.
    @ViewBuilder
    private var bannerIndicator: some View {
        let candidates = heroCandidates
        if candidates.count > 1 {
            HStack(spacing: 7) {
                ForEach(candidates.indices, id: \.self) { index in
                    Capsule(style: .continuous)
                        .fill(index == currentHeroIndex
                              ? Color.white
                              : Color.white.opacity(0.35))
                        .frame(width: index == currentHeroIndex
                               ? 24 : 8,
                               height: 8)
                }
            }
            .padding(.horizontal, 16)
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
            .shadow(color: .black.opacity(0.35),
                    radius: 14, y: 4)
            .animation(.easeInOut(duration: 0.35),
                       value: currentHeroIndex)
            .accessibilityHidden(true)
        }
    }

    private var currentHeroIndex: Int {
        let candidates = heroCandidates
        guard !candidates.isEmpty else { return 0 }
        return heroIndex % candidates.count
    }

    /// Top inset when no banner is on screen: clear of the
    /// 76-tall top/minimal bar at the 60 top margin (+32 gap),
    /// or just the 60 margin beside the sidebar.
    private var noHeroTopPadding: CGFloat {
        store.settings.navigationStyle == .sidebar ? 60 : 132
    }

    /// Chrome fade from scroll position, with hysteresis so
    /// the bar never flickers at the threshold: fade out
    /// once Home has scrolled well past the banner, back in
    /// near the top. RootView owns the actual opacity (and
    /// never fades while chrome holds focus).
    private func updateChromeFaded(scrollOffset: CGFloat) {
        if scrollOffset < -520 {
            if !chromeFaded { chromeFaded = true }
        } else if scrollOffset > -300 {
            if chromeFaded { chromeFaded = false }
        }
    }

    /// Focus-based backup for the same fade (detail-return
    /// to a deep row, programmatic focus): banner and the
    /// first row keep the chrome, anything deeper fades it.
    private func updateChromeFaded(for target: HomeFocus) {
        switch target {
        case .banner, .onboarding, .retry, .emptyAddons:
            chromeFaded = false
        case .tonight, .platform:
            chromeFaded = true
        case .poster(let rowID, _):
            // Continue Watching / row 1 keep the chrome;
            // anything deeper (row 1 under Continue, rows
            // 2-7) fades it.
            let index = posterRows.firstIndex {
                $0.id == rowID
            } ?? 0
            chromeFaded = index >= 1
        }
    }

    /// Focus fell to nil while Home is on screen. If chrome
    /// legitimately took it, the resign notification marks
    /// chromeOwnsFocus within the same runloop and this
    /// does nothing. Otherwise the assignment was dropped
    /// (hero identity change mid-load, lazy-row churn —
    /// the intermittent dead-arrows state): restore the
    /// last Home focus, validated against what is on
    /// screen now. Sheets, the launch picker/splash, and
    /// pushed pages all suppress it.
    private func scheduleFocusWatchdog() {
        focusWatchdogToken += 1
        let token = focusWatchdogToken
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.4) {
            guard token == focusWatchdogToken,
                  focus == nil, homeVisible,
                  !chromeOwnsFocus, !focusBlocked,
                  !showTonight, selectedPlatform == nil,
                  !awaitingReturn
            else { return }
            // Empty-addons onboarding included: excluding it
            // left a dropped onboarding claim stranded.
            if store.enabledAddons.isEmpty {
                focus = .onboarding
                return
            }
            focus = validatedRestoreTarget()
                ?? (displayedHero != nil
                    ? .banner
                    : (firstPosterFocus() ?? .tonight))
        }
    }

    /// Default focus: launch (or splash finish) lands on the
    /// banner; with no banner, on the first poster; with no
    /// content, on Tonight/retry/onboarding. Claimed once
    /// per launch (RootView's flag) or once per splash, and
    /// never over a restored detail-return position.
    private func claimInitialFocusIfNeeded() {
        guard !focusBlocked, !chromeOwnsFocus,
              pendingForcedFocus || !initialFocusClaimed,
              !awaitingReturn else { return }
        // The system may park focus on Tonight/a local-row
        // poster before catalogs arrive; the launch landing
        // still wins over that placeholder. But once catalogs
        // have settled and focus is somewhere, the user put
        // it there — never yank it to a late banner.
        if focus != nil, catalogsLoadedOnce,
           !pendingForcedFocus {
            initialFocusClaimed = true
            return
        }
        let target: HomeFocus?
        if store.enabledAddons.isEmpty {
            target = .onboarding
        } else if displayedHero != nil {
            target = .banner
        } else if let firstPoster = firstPosterFocus() {
            // Only once catalogs settled, so a late banner
            // still wins the launch landing. (Continue
            // Watching is local and ready earlier, but the
            // banner still owns the launch landing.)
            target = catalogsLoadedOnce ? firstPoster : nil
        } else if catalogsLoadedOnce,
                  let platform = platformCollections.first {
            target = .platform(id: platform.id)
        } else if catalogsLoadedOnce {
            // Retry exists only in the empty state; with
            // recommendations but no rows, Tonight is the
            // stop actually on screen.
            target = emptyCatalogStateVisible
                ? .retry : .tonight
        } else {
            target = nil
        }
        guard let target else { return }
        focus = target
        // Verify the claim actually stuck before clearing
        // the pending flags. Assigning FocusState while the
        // splash/picker overlay or RootView's .disabled flip
        // was still settling intermittently dropped the
        // assignment; clearing pendingForcedFocus anyway
        // stranded focus (dead arrows / system-parked spot)
        // with no retry. Retry a bounded number of times
        // while focus is nil or still not on target and the
        // user has not taken over (focus elsewhere after
        // catalogs settled ends the claim, handled above).
        focusClaimAttempts += 1
        let attempt = focusClaimAttempts
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.15) {
            guard attempt == focusClaimAttempts else { return }
            if focus == target {
                initialFocusClaimed = true
                pendingForcedFocus = false
                focusClaimAttempts = 0
            } else if attempt < 10, !focusBlocked,
                      !chromeOwnsFocus {
                claimInitialFocusIfNeeded()
            } else {
                // Give up cleanly: system focus stands, and a
                // later forced claim can still run.
                initialFocusClaimed = true
                pendingForcedFocus = false
                focusClaimAttempts = 0
            }
        }
    }

    /// The empty-catalog state (Retry/Add-ons) is on screen.
    private var emptyCatalogStateVisible: Bool {
        catalogsLoadedOnce
            && !store.enabledAddons.isEmpty
            && displayRows.isEmpty
            && continueRow == nil
            && platformCollections.isEmpty
            && recommendations.isEmpty
    }

    /// The restore target, validated against what is actually
    /// on screen now (a title removed from قائمتي on its
    /// detail page must not strand focus on a missing poster).
    private func validatedRestoreTarget() -> HomeFocus? {
        // Fallback chain shared by vanished targets.
        func fallback() -> HomeFocus? {
            if store.enabledAddons.isEmpty {
                return .onboarding
            }
            if displayedHero != nil { return .banner }
            if let first = firstPosterFocus() { return first }
            if let platform = platformCollections.first {
                return .platform(id: platform.id)
            }
            return emptyCatalogStateVisible ? .retry : .tonight
        }
        switch lastHomeFocus {
        case .banner:
            return displayedHero != nil
                ? .banner : fallback()
        case .poster(let rowID, let itemID):
            // itemID is type-scoped; a bare id still matches
            // its first title (older restore state).
            let exists = posterRows.contains { row in
                row.id == rowID
                    && row.items.contains {
                        $0.typeScopedID == itemID
                            || $0.id == itemID
                    }
            }
            return exists
                ? .poster(rowID: rowID, itemID: itemID)
                : fallback()
        case .platform(let platformID):
            return platformCollections.contains {
                $0.id == platformID
            } ? lastHomeFocus : fallback()
        case .tonight:
            // Tonight renders only in the add-ons branch.
            return store.enabledAddons.isEmpty
                ? .onboarding : .tonight
        case .onboarding:
            return store.enabledAddons.isEmpty
                ? .onboarding : fallback()
        case .retry, .emptyAddons:
            return emptyCatalogStateVisible
                ? lastHomeFocus : fallback()
        case nil:
            return nil
        }
    }

    private func firstPosterFocus() -> HomeFocus? {
        // Continue Watching first when present (banner-down
        // lands there), else row 1.
        guard let firstRow = posterRows.first,
              let firstItem = firstRow.items.first
        else { return nil }
        return .poster(rowID: firstRow.id,
                       itemID: firstItem.typeScopedID)
    }

    /// Remote control of the banner while it holds focus —
    /// every direction is handled, nothing traps:
    /// left/right = previous/next title (mirrored in RTL,
    /// where "next" is leftwards), up = nav pill, down =
    /// first poster (Tonight only when there are no rows).
    /// A manual move resets the rotation timer and restarts
    /// the trailer dwell for the new title.
    private func handleHeroMove(_ direction: MoveCommandDirection) {
        switch direction {
        case .left, .right:
            let candidates = heroCandidates
            guard candidates.count > 1 else { return }
            let isRTL = store.settings.language.layoutDirection
                == .rightToLeft
            let forward = (direction == .left) == isRTL
            let next = (currentHeroIndex
                + (forward ? 1 : candidates.count - 1))
                % candidates.count
            stopPreview()
            withAnimation(.easeInOut(duration: 0.5)) {
                heroIndex = next
            }
            heroManualToken += 1
            schedulePreview(for: candidates[next])
        case .up:
            // Resign Home focus before the chrome claims
            // it; two non-nil FocusStates fought and focus
            // snapped back (indicator stuck on الرئيسية).
            chromeOwnsFocus = true
            focus = nil
            NotificationCenter.default.post(
                name: .wamdaFocusChrome, object: nil)
        case .down:
            moveDownFromBanner(attempt: 0)
        @unknown default:
            break
        }
    }

    /// Banner-down, verified: the move command is consumed
    /// by the banner, so a dropped focus assignment (first
    /// row not yet materialized during catalog load) used
    /// to strand the user on the banner with dead Down.
    /// Assign, check it stuck, and on failure scroll the
    /// first row into existence and retry — bounded, and
    /// only while focus is still on the banner or nil, so
    /// a user move in between is never yanked back.
    private func moveDownFromBanner(attempt: Int) {
        let target = firstPosterFocus()
            ?? platformCollections.first.map {
                HomeFocus.platform(id: $0.id)
            }
            ?? .tonight
        if attempt >= 1, let firstRow = posterRows.first {
            scrollToRowID = firstRow.id
            scrollToRowToken += 1
        }
        focus = target
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.18) {
            guard focus == .banner || focus == nil,
                  homeVisible, !chromeOwnsFocus
            else { return }
            if attempt < 4 {
                moveDownFromBanner(attempt: attempt + 1)
            } else if focus != .tonight {
                // Last resort: Tonight is always in the
                // hierarchy, so Down always lands somewhere.
                focus = .tonight
            }
        }
    }

    /// First-run welcome: Wamda ships empty (Origin-style), so the
    /// one thing a new user must do is add an add-on. Big glass card,
    /// numbered steps, and a button that jumps straight to
    /// Settings -> Add-ons with the manifest field ready.
    private var onboardingCard: some View {
        VStack(spacing: 32) {
            ZStack {
                Circle()
                    .fill(store.palette.surface)
                    .frame(width: 150, height: 150)
                Image(systemName: "film")
                    .font(.system(size: 72, weight: .semibold))
                    .foregroundColor(store.palette.secondaryText)
            }
            VStack(spacing: 14) {
                Text(store.tr("أهلًا بك في Wamda",
                              "Welcome to Wamda"))
                    .font(WamdaTypography.displayFont(
                        store.settings, size: 56, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(store.tr(
                    "Wamda يجي فارغ بدون أي محتوى أو مصادر — مثل Stremio Origin. المحتوى يجي من إضافاتك أنت، وبمجرد ما تضيف إضافة بتظهر كتالوجاتها وأفلامها ومسلسلاتها هنا.",
                    "Wamda ships empty with no content or sources — like Stremio Origin. Content comes from your own add-ons; once you add one, its catalogs, movies and shows appear here."))
                    .font(WamdaTypography.font(store.settings,
                                               size: 30))
                    .foregroundColor(store.palette.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 1080)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 18) {
                onboardingStep(1, store.tr(
                    "انسخ رابط manifest الإضافة من حسابك (ينتهي بـ manifest.json)",
                    "Copy your add-on manifest URL (ends in manifest.json)"))
                onboardingStep(2, store.tr(
                    "الصقه في قسم الإضافات واضغط استيراد",
                    "Paste it in the Add-ons section and tap Import"))
                onboardingStep(3, store.tr(
                    "ارجع للرئيسية وبتشوف المحتوى جاهز",
                    "Come back Home and your content is ready"))
            }
            Button {
                store.requestedSettingsSection = "addons"
                store.requestedAppSection = "settings"
            } label: {
                Label(store.tr("إضافة إضافة", "Add an Add-on"),
                      systemImage: "puzzlepiece.extension.fill")
                    .font(WamdaTypography.font(
                        store.settings, size: 34, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                    .lineLimit(1)
                    .padding(.horizontal, 48)
                    .padding(.vertical, 22)
                    .background(store.palette.surface)
                    .cornerRadius(18)
            }
            .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.06))
            .focused($focus, equals: .onboarding)
            // Native focus: up reaches the nav pill by
            // geometry. The old onMoveCommand swallowed
            // left/right and its chrome claim fought this
            // view's FocusState.
            Text("https://…/manifest.json")
                .font(.system(size: 24, design: .monospaced))
                .foregroundColor(store.palette.secondaryText)
                .lineLimit(1)
        }
        .padding(.horizontal, 72)
        .padding(.vertical, 48)
        .frame(maxWidth: 1380)
        .background(
            RoundedRectangle(cornerRadius: 36, style: .continuous)
                .fill(.ultraThinMaterial.opacity(0.65))
                .overlay(
                    RoundedRectangle(cornerRadius: 36,
                                     style: .continuous)
                        .stroke(Color.white.opacity(0.14),
                                lineWidth: 2)))
        .shadow(color: Color.black.opacity(0.4),
                radius: 40, y: 16)
        .padding(.horizontal, 120)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
    }

    private func onboardingStep(_ number: Int,
                                _ text: String) -> some View {
        HStack(spacing: 20) {
            Text("\(number)")
                .font(WamdaTypography.font(
                    store.settings, size: 28, weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .frame(width: 52, height: 52)
                .background(Circle().fill(store.palette.surface))
            Text(text)
                .font(WamdaTypography.font(store.settings,
                                           size: 30))
                .foregroundColor(store.palette.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 980, alignment: .leading)
        }
    }

    /// Banner trailer dwell: resting on the banner for the
    /// configured delay (off/1/3/5 s, default 3) plays its
    /// trailer muted over the artwork (direct streams only;
    /// YouTube-only trailers simply don't preview). No
    /// history/Trakt pollution. The trailer
    /// lookup runs during the wait so playback starts right at
    /// the delay; moving focus cancels both.
    private func schedulePreview(for item: MetaPreview) {
        previewTask?.cancel()
        guard let delay = store.settings.trailerPreviewDelay.seconds
        else {
            stopPreview()
            return
        }
        if previewItem?.typeScopedID == item.typeScopedID,
           previewTrailer != nil {
            return
        }
        stopPreview()
        previewTask = Task { @MainActor in
            async let fetchedTrailer = DiscoveryService.directTrailer(
                for: item, store: store)
            try? await Task.sleep(
                nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled,
                  let trailer = await fetchedTrailer else { return }
            // Still resting on this exact banner title?
            // A focus/hero/profile change during the dwell
            // must not start a trailer over another title.
            guard !Task.isCancelled, focus == .banner,
                  displayedHero?.typeScopedID
                    == item.typeScopedID else { return }
            withAnimation {
                previewItem = item
                previewTrailer = trailer
            }
        }
    }

    private func stopPreview() {
        previewTask?.cancel()
        previewTask = nil
        if previewTrailer != nil {
            withAnimation {
                previewTrailer = nil
                previewItem = nil
            }
        }
    }

    /// Trakt recommendations; posters resolved via add-on meta by
    /// IMDb/TMDB id (bounded), opening detail through the same meta.
    private func loadRecommendations() async {
        guard store.trakt.isConnected, !recommendationsLoaded else {
            return
        }
        recommendationsLoaded = true
        recommendationsGeneration += 1
        let generation = recommendationsGeneration
        let profileID = store.activeProfileID
        let language = store.settings.language
        func isCurrent() -> Bool {
            generation == recommendationsGeneration
                && profileID == store.activeProfileID
                && language == store.settings.language
                && !Task.isCancelled
        }
        let recs = await store.trakt.fetchRecommendations(limit: 14)
        guard isCurrent() else {
            // Superseded (profile/language switch): the new
            // load owns recommendationsLoaded; do not publish
            // the previous profile's picks.
            return
        }
        guard !recs.isEmpty else { return }
        let client = AddonClient(
            preferredLanguage:
                store.settings.language == .arabic
                    ? "ar" : "en")
        var resolved: [MetaPreview] = []
        var seen = Set<String>()
        for rec in recs.prefix(14) {
            var preview = MetaPreview(
                id: rec.metaID, type: rec.type, name: rec.name,
                description: rec.overview,
                genres: rec.genres.isEmpty ? nil : rec.genres)
            for addon in store.enabledAddons {
                guard let resource = addon.manifest
                        .resource(named: "meta"),
                      resource.matches(type: rec.type,
                                       id: rec.metaID) else {
                    continue
                }
                if let detail = try? await client.meta(
                    addon: addon, type: rec.type, id: rec.metaID) {
                    preview = detail.asPreview
                    preview.sourceManifestURL = addon.manifestURL
                    break
                }
            }
            guard isCurrent() else { return }
            if seen.insert(preview.typeScopedID).inserted {
                resolved.append(preview)
            }
        }
        guard isCurrent() else { return }
        recommendations = store.kidsFiltered(resolved)
    }

    /// Local rows (Continue / My List / smart / collections) from
    /// profile data only — synchronous and cheap, safe to re-run on
    /// every My List change. Catalog rows are untouched here, so
    /// adding a movie can never blank them (bug 33).
    private func loadLocalRows() {
        // Build into a copy and publish once: assigning each
        // row separately fired onChange(rowItems) (and the
        // curated recompute) once per local row.
        var updated = rowItems
        for row in visibleRows {
            switch row.kind {
            case .continueWatching:
                // Continue items carry progress from Wamda playback
                // and from Trakt pulls (incl. Infuse), newest first.
                // Library items with legacy progress merge in too.
                var seen = Set<String>()
                var items: [MetaPreview] = []
                let sortedContinue = store.activeProfile.continueItems
                    .sorted { $0.updatedAt > $1.updatedAt }
                for item in sortedContinue
                where item.progress > 0 && item.progress < 0.95 {
                    guard seen.insert(item.type.lowercased() + "|" + item.metaID).inserted else { continue }
                    items.append(MetaPreview(
                        id: item.metaID, type: item.type,
                        name: item.name, poster: item.poster))
                }
                for item in store.activeProfile.library
                where (store.activeProfile.progress[item.metaID] ?? 0) > 0 {
                    guard seen.insert(item.type.lowercased() + "|" + item.metaID).inserted else { continue }
                    items.append(MetaPreview(
                        id: item.metaID, type: item.type,
                        name: item.name, poster: item.poster))
                }
                updated[row.id] = store.kidsFiltered(items)
            case .library:
                updated[row.id] = store.myListItems.map {
                    MetaPreview(id: $0.metaID, type: $0.type,
                                name: $0.name, poster: $0.poster,
                                background: $0.background)
                }
            case .smartTopRated:
                updated[row.id] = store.myListItems
                    .filter { ($0.rating ?? 0) > 0 }
                    .sorted { ($0.rating ?? 0) > ($1.rating ?? 0) }
                    .prefix(20)
                    .map {
                        MetaPreview(id: $0.metaID, type: $0.type,
                                    name: $0.name, poster: $0.poster,
                                    background: $0.background)
                    }
            case .smartUnwatched:
                updated[row.id] = store.myListItems.filter { item in
                    !store.isWatched(videoID: item.metaID)
                        && (store.activeProfile
                            .progress[item.metaID] ?? 0) < 0.05
                        && !store.activeProfile.continueItems
                            .contains { $0.metaID == item.metaID }
                }.map {
                    MetaPreview(id: $0.metaID, type: $0.type,
                                name: $0.name, poster: $0.poster,
                                background: $0.background)
                }
            case .smartNewThisWeek:
                let cutoff = Date().addingTimeInterval(-7 * 86400)
                    .timeIntervalSince1970
                updated[row.id] = store.myListItems
                    .filter { ($0.addedAt ?? 0) >= cutoff }
                    .sorted { ($0.addedAt ?? 0) > ($1.addedAt ?? 0) }
                    .map {
                        MetaPreview(id: $0.metaID, type: $0.type,
                                    name: $0.name, poster: $0.poster,
                                    background: $0.background)
                    }
            case .collection:
                let collection = store.activeProfile.collections
                    .first { $0.id == row.collectionID }
                updated[row.id] = (collection?.items ?? []).map {
                    MetaPreview(id: $0.metaID, type: $0.type,
                                name: $0.name, poster: $0.poster)
                }
            case .catalog:
                break // fetched in loadCatalogRows
            }
        }
        if updated != rowItems {
            rowItems = updated
        }
        refreshContinueCache()
    }

    /// One catalog fetch: a configured/synthesized/fallback row
    /// resolved against an enabled add-on.
    private struct CatalogJob {
        var row: HomeRowConfig
        var addon: InstalledAddon
        var type: String
        var catalogID: String
    }

    /// Catalog rows from add-ons. Fetches run concurrently (one
    /// slow add-on no longer blocks every row), each row
    /// publishes as it arrives, a failed fetch keeps previously
    /// loaded items, and loaded items are shared with the
    /// screensaver.
    ///
    /// Item 18 («ما وصل محتوى من إضافاتك بعد» despite add-ons):
    /// if the configured/synthesized rows resolve to nothing or
    /// all come back empty while enabled add-ons DO declare
    /// catalogs, rows are rebuilt directly from those add-ons
    /// (`fallbackCatalogRows`) and fetched — Home regenerates
    /// from the enabled add-ons on appear/refresh/retry, not
    /// only at manual import time.
    private func loadCatalogRows() async {
        // No in-flight guard: the .task(id:) caller cancels the
        // previous load when add-ons change, and the fetch loop
        // checks cancellation per row — a guard here would
        // swallow the reload for a newly added add-on. A
        // generation token guards publishing instead: only
        // the newest load may write rows/state.
        guard !store.enabledAddons.isEmpty else { return }
        catalogLoadGeneration += 1
        let generation = catalogLoadGeneration
        isLoadingCatalogs = true
        lastCatalogAttempt = Date()
        defer {
            // A cancelled/superseded load must NOT mark
            // catalogs loaded: that claimed focus on the
            // empty/retry state and suppressed the real
            // load's landing (intermittent no-posters).
            if generation == catalogLoadGeneration,
               !Task.isCancelled {
                isLoadingCatalogs = false
                catalogsLoadedOnce = true
            }
        }
        loadError = nil

        // Prune stale state from removed/disabled add-ons and
        // deleted/hidden rows: their old items stayed in the
        // pool (and on the banner) because nothing ever
        // removed rowItems for rows that no longer exist.
        refreshVisibleRows()
        let enabledURLs = Set(
            store.enabledAddons.map(\.manifestURL))
        let configuredIDs = Set(
            store.settings.homeRows.map(\.id))
        fallbackCatalogRows = fallbackCatalogRows.filter {
            guard let url = $0.addonManifestURL else {
                return false
            }
            return enabledURLs.contains(url)
                && !configuredIDs.contains($0.id)
        }
        refreshVisibleRows()
        let visibleIDs = Set(visibleRows.map(\.id))
        rowItems = rowItems.filter {
            visibleIDs.contains($0.key)
        }

        // Fallback rows are not configured rows: excluding
        // them here is what lets an empty configured load be
        // detected (and a recovered one clear the fallback).
        let fallbackIDs = Set(fallbackCatalogRows.map(\.id))
        let configuredJobs = catalogJobs(
            for: visibleRows.filter {
                $0.kind == .catalog
                    && !fallbackIDs.contains($0.id)
            })
        await fetchCatalogJobs(configuredJobs,
                               generation: generation)
        guard !Task.isCancelled,
              generation == catalogLoadGeneration else {
            return
        }

        // Only configured/synthesized rows count here: old
        // fallback items must not mask an empty configured
        // load (or keep stale fallback rows alive forever).
        let configuredRowIDs = Set(configuredJobs.map(\.row.id))
        let catalogItemsEmpty = configuredRowIDs
            .allSatisfy { (rowItems[$0] ?? []).isEmpty }
        if !catalogItemsEmpty, !fallbackCatalogRows.isEmpty {
            fallbackCatalogRows = []
            refreshVisibleRows()
            scheduleCuratedRefresh()
        }
        if catalogItemsEmpty {
            let directRows = directCatalogRows()
            let directJobs = catalogJobs(for: directRows)
            if !directJobs.isEmpty {
                fallbackCatalogRows = directRows
                refreshVisibleRows()
                await fetchCatalogJobs(directJobs,
                                       generation: generation)
                guard !Task.isCancelled,
                      generation == catalogLoadGeneration else {
                    return
                }
            }
        }
        await fetchPlatformCatalogs(generation: generation)
        guard !Task.isCancelled,
              generation == catalogLoadGeneration else {
            return
        }
        // Final rows now (not after the debounce), so the
        // loaded-once focus claim targets what is on screen.
        curatedRefreshTask?.cancel()
        curatedRefreshTask = nil
        refreshHeroCandidates()
        refreshCuratedRows()
        publishCatalogItems()
    }

    /// Platform collections from manifest-declared extras:
    /// a catalog whose extra options include a platform
    /// (genre/provider/network = "Netflix" and kin) is
    /// fetched with exactly that declared extra — the
    /// protocol-correct way to ask an add-on for a
    /// platform's titles. Catalogs NAMED for a platform
    /// already arrive through the normal pool; a named
    /// catalog that requires an extra (so the pool skipped
    /// it) gets one bare attempt here. Series catalogs
    /// first, bounded jobs, published only by the newest
    /// load generation. No matches = no fetch, and the
    /// platform row shows its honest fallback tiles.
    private func fetchPlatformCatalogs(
        generation: Int) async {
        struct Job {
            var platformID: String
            var addon: InstalledAddon
            var type: String
            var catalogID: String
            var extra: [String: String]
            var isSeries: Bool
        }
        var jobs: [Job] = []
        var seen = Set<String>()
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? [] {
                let type = catalog.type.lowercased()
                guard ["series", "tv", "show",
                       "movie", "film"].contains(type)
                else { continue }
                let isSeries = type != "movie"
                    && type != "film"
                for extra in catalog.extra ?? [] {
                    for option in extra.options ?? [] {
                        for platformID in Self.platformIDs(
                            inCatalogText: option) {
                            let key = "\(addon.manifestURL)"
                                + "|\(catalog.type)"
                                + "|\(catalog.id)"
                                + "|\(extra.name)=\(option)"
                            guard seen.insert(key).inserted
                            else { continue }
                            jobs.append(Job(
                                platformID: platformID,
                                addon: addon,
                                type: catalog.type,
                                catalogID: catalog.id,
                                extra: [extra.name: option],
                                isSeries: isSeries))
                        }
                    }
                }
                // Named for a platform but not bare-loadable
                // (required extra): one bare attempt.
                let requiresExtra = catalog.extra?.contains {
                    $0.isRequired == true
                } ?? false
                if requiresExtra {
                    let haystack = ((catalog.name ?? "")
                        + " " + catalog.id).lowercased()
                    for platformID in Self.platformIDs(
                        inCatalogText: haystack) {
                        let key = "\(addon.manifestURL)"
                            + "|\(catalog.type)|\(catalog.id)"
                            + "|bare"
                        guard seen.insert(key).inserted
                        else { continue }
                        jobs.append(Job(
                            platformID: platformID,
                            addon: addon, type: catalog.type,
                            catalogID: catalog.id, extra: [:],
                            isSeries: isSeries))
                    }
                }
            }
        }
        jobs.sort { $0.isSeries && !$1.isSeries }
        jobs = Array(jobs.prefix(24))
        guard !jobs.isEmpty else {
            if generation == catalogLoadGeneration {
                platformExtraItems = [:]
            }
            return
        }
        let client = AddonClient(
            preferredLanguage:
                store.settings.language == .arabic
                    ? "ar" : "en")
        var collected: [String: [MetaPreview]] = [:]
        await withTaskGroup(
            of: (String, [MetaPreview]).self) { group in
            var iterator = jobs.makeIterator()
            func enqueueNext() {
                guard let job = iterator.next() else { return }
                group.addTask {
                    let items = (try? await client.catalog(
                        addon: job.addon, type: job.type,
                        catalogID: job.catalogID,
                        extra: job.extra)) ?? []
                    return (job.platformID,
                            Array(items.prefix(60)))
                }
            }
            for _ in 0..<min(4, jobs.count) { enqueueNext() }
            for await (platformID, items) in group {
                if Task.isCancelled
                    || generation != catalogLoadGeneration {
                    group.cancelAll()
                    break
                }
                collected[platformID, default: []]
                    .append(contentsOf: items)
                enqueueNext()
            }
        }
        guard !Task.isCancelled,
              generation == catalogLoadGeneration
        else { return }
        platformExtraItems = collected
    }

    /// Rows for every bare-loadable catalog of every enabled
    /// add-on, keyed exactly like `synthesizedCatalogRows` so
    /// they de-duplicate against configured rows.
    private func directCatalogRows() -> [HomeRowConfig] {
        var rows: [HomeRowConfig] = []
        // Configured rows (hidden included) are never
        // rebuilt as fallback: hiding a custom/catalog row
        // then emptying the rest resurrected it here.
        let configuredIDs = Set(
            store.settings.homeRows.map(\.id))
        var seenRowIDs = Set<String>()
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? [] {
                let requiresExtra = catalog.extra?.contains {
                    $0.isRequired == true
                } ?? false
                if requiresExtra { continue }
                let rowID = "catalog|\(addon.manifestURL)"
                    + "|\(catalog.type)|\(catalog.id)"
                if configuredIDs.contains(rowID) { continue }
                guard seenRowIDs.insert(rowID).inserted
                else { continue }
                rows.append(HomeRowConfig(
                    id: rowID,
                    kind: .catalog,
                    title: catalog.name ?? addon.manifest.name,
                    addonManifestURL: addon.manifestURL,
                    catalogType: catalog.type,
                    catalogID: catalog.id))
            }
        }
        return rows
    }

    private func catalogJobs(
        for rows: [HomeRowConfig]) -> [CatalogJob] {
        var seenRowIDs = Set<String>()
        return rows.compactMap { row in
            guard seenRowIDs.insert(row.id).inserted
            else { return nil }
            guard let manifestURL = row.addonManifestURL,
                  let type = row.catalogType,
                  let catalogID = row.catalogID,
                  let addon = store.enabledAddons.first(
                    where: { $0.manifestURL == manifestURL })
            else { return nil }
            return CatalogJob(row: row, addon: addon,
                              type: type, catalogID: catalogID)
        }
    }

    /// Fetch up to 4 catalogs at a time; publish each row as it
    /// lands. Errors keep whatever the row already had and only
    /// surface when nothing at all loaded.
    private func fetchCatalogJobs(
        _ jobs: [CatalogJob], generation: Int) async {
        guard !jobs.isEmpty else { return }
        let client = AddonClient(
            preferredLanguage:
                store.settings.language == .arabic
                    ? "ar" : "en")
        var firstError: String?
        await withTaskGroup(
            of: (String, [MetaPreview]?, String?).self) { group in
            var iterator = jobs.makeIterator()
            func enqueueNext() {
                guard let job = iterator.next() else { return }
                group.addTask {
                    do {
                        let items = try await client.catalog(
                            addon: job.addon, type: job.type,
                            catalogID: job.catalogID)
                        // Cap per-row items: huge catalogs cost
                        // memory and focus time.
                        return (job.row.id,
                                items
                                    .deduplicatedByTypeScopedID(
                                        limit: 60), nil)
                    } catch {
                        return (job.row.id, nil,
                                error.localizedDescription)
                    }
                }
            }
            for _ in 0..<min(4, jobs.count) { enqueueNext() }
            for await (rowID, items, error) in group {
                if Task.isCancelled
                    || generation != catalogLoadGeneration {
                    group.cancelAll()
                    break
                }
                if let items {
                    if (!items.isEmpty
                        || (rowItems[rowID] ?? []).isEmpty),
                       rowItems[rowID] != items {
                        rowItems[rowID] = items
                    }
                } else {
                    if rowItems[rowID] == nil {
                        rowItems[rowID] = []
                    }
                    if firstError == nil { firstError = error }
                }
                // Screensaver pool publishes once at the end
                // of the load; per-arrival publishing rescanned
                // every row/item for each catalog that landed.
                enqueueNext()
            }
        }
        if let firstError,
           generation == catalogLoadGeneration,
           rowItems.values.allSatisfy({ $0.isEmpty }) {
            loadError = firstError
        }
    }

    private func publishCatalogItems() {
        var items: [MetaPreview] = []
        for row in visibleRows where row.kind == .catalog {
            items.append(contentsOf: rowItems[row.id] ?? [])
        }
        // Screensaver pool: kids-filtered at publish time,
        // so adult posters never play over a kids profile.
        store.publishHomeCatalogItems(
            store.kidsFiltered(items)
                .deduplicatedByTypeScopedID(limit: 80))
    }
}

/// One Home poster row. Deliberately simpler than the shared
/// PosterRow (Components.swift): focus is Home's single
/// FocusState (so banner-down, detail-return restore and
/// scroll position all speak the same language), focus only
/// scales the poster with a snowy-glass border, and
/// the row NEVER claims
/// focus on appear — the old restore-on-appear yanked focus
/// whenever a lazy row scrolled into existence.
///
/// The horizontal ScrollView is LTR even in Arabic UI: with
/// the app in .rightToLeft, SwiftUI mirrors the row's
/// anchoring but tvOS focus geometry does not follow (first
/// poster unreachable, right-move dead). First poster at the
/// physical left, Right = next, Left = previous, like every
/// tvOS row; the row title and poster text stay RTL.
private struct HomePosterRow: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.wamdaLeadingChromeInset)
    private var leadingChromeInset
    let rowID: String
    let title: String
    let items: [MetaPreview]
    /// Top-10 rows: rank number over each poster's corner.
    var ranked: Bool = false
    /// أكمل المشاهدة: saved progress (0...1) per item id,
    /// drawn as a bar along the poster's bottom edge.
    var progressByItemID: [String: Double] = [:]
    @FocusState.Binding var focus: HomeView.HomeFocus?

    init(rowID: String, title: String, items: [MetaPreview],
         ranked: Bool = false,
         progressByItemID: [String: Double] = [:],
         focus: FocusState<HomeView.HomeFocus?>.Binding) {
        self.rowID = rowID
        self.title = title
        self.ranked = ranked
        self.progressByItemID = progressByItemID
        // Items arrive de-duplicated (type-scoped) from the
        // cached row builders; re-deduping here ran a Set
        // pass per row on every focus move.
        self.items = Array(items.prefix(60))
        self._focus = focus
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(title)
                .font(WamdaTypography.font(
                    store.settings,
                    size: WamdaMetrics.rowTitleSize,
                    weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .shadow(color: .black.opacity(0.45),
                        radius: 8, y: 2)
                // Complete row titles: wrap, never clip.
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 90 + leadingChromeInset)
                .padding(.trailing, 90)
                .frame(maxWidth: .infinity, alignment: .leading)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top,
                           spacing: WamdaMetrics.itemSpacing) {
                    ForEach(Array(items.enumerated()),
                            id: \.element.typeScopedID) {
                        index, meta in
                        NavigationLink(value: meta) {
                            // No morph (item 3): the focused
                            // poster stays a full portrait
                            // poster, scale + glass only.
                            PosterCard(meta: meta)
                                .overlay(alignment: .bottom) {
                                    if let progress =
                                        progressByItemID[
                                            meta.typeScopedID],
                                       progress > 0 {
                                        // Continue-watching
                                        // progress bar, inset
                                        // inside the poster.
                                        // Fixed poster geometry,
                                        // no GeometryReader per
                                        // continue poster.
                                        let barWidth = max(
                                            WamdaMetrics
                                                .posterWidth(
                                                    store.settings)
                                                - 28, 0)
                                        ZStack(
                                            alignment: .leading) {
                                            Capsule()
                                                .fill(Color.white
                                                    .opacity(0.35))
                                                .frame(
                                                    width: barWidth)
                                            Capsule()
                                                .fill(Color.white)
                                                .frame(width:
                                                    barWidth
                                                    * min(max(
                                                        progress,
                                                        0), 1))
                                        }
                                        .frame(width: barWidth,
                                               height: 7)
                                        .padding(.horizontal, 14)
                                        // Sit on the poster,
                                        // above the optional
                                        // title block below it.
                                        .padding(.bottom,
                                            store.settings
                                                .showPosterTitle
                                            ? 14 + 12 + 76 * min(
                                                store.settings
                                                    .textScale, 1.6)
                                            : 14)
                                        .shadow(
                                            color: .black
                                                .opacity(0.6),
                                            radius: 4, y: 1)
                                        .allowsHitTesting(false)
                                    }
                                }
                                .overlay(alignment: .bottomLeading) {
                                    if ranked {
                                        Text(rankLabel(index + 1))
                                            .font(WamdaTypography
                                                .displayFont(
                                                    store.settings,
                                                    size: 92,
                                                    weight: .bold))
                                            .foregroundColor(.white)
                                            .shadow(
                                                color: .black
                                                    .opacity(0.85),
                                                radius: 6, y: 3)
                                            .padding(.leading, 10)
                                            .padding(.bottom, 34)
                                            .allowsHitTesting(false)
                                    }
                                }
                        }
                        .buttonStyle(
                            WamdaPosterFocusButtonStyle())
                        .focused($focus, equals: .poster(
                            rowID: rowID,
                            itemID: meta.typeScopedID))
                    }
                }
                // Row scrolls LTR; the overlay sidebar sits on
                // the UI-leading side (physical right in
                // Arabic), so its clearance goes on the row's
                // trailing end in RTL, leading end in LTR.
                .padding(.leading, 90
                         + (isRTL ? 0 : leadingChromeInset))
                .padding(.trailing, 90
                         + (isRTL ? leadingChromeInset : 0))
                // Room for the focus scale so the focused
                // poster is never clipped by the row.
                .padding(.vertical, 18)
            }
            .environment(\.layoutDirection, .leftToRight)
            .frame(maxWidth: .infinity)
            // One focus section per row: up/down between rows
            // lands on the nearest poster first, then remembers
            // the column you left each row at.
            .focusSection()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var isRTL: Bool {
        store.settings.language.layoutDirection == .rightToLeft
    }

    /// Rank in Arabic-Indic digits (١…١٠) in Arabic UI,
    /// matching the أفضل ١٠ row titles.
    private func rankLabel(_ rank: Int) -> String {
        guard store.settings.language == .arabic
        else { return "\(rank)" }
        let digits = ["٠", "١", "٢", "٣", "٤",
                      "٥", "٦", "٧", "٨", "٩"]
        return String(rank).compactMap {
            $0.wholeNumberValue.map { digits[$0] }
        }.joined()
    }
}

/// Home scroll offset (content minY) for the chrome fade.
private struct HomeScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat,
                       nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// One streaming-platform tile (Home row 8): the platform's
/// own series artwork slowly drifting (Ken Burns) under a
/// moving shine and the platform name, so the row feels
/// alive without sliding focusable tiles around. Fallback
/// tiles (no platform data from the add-ons) keep the same
/// animated treatment over a brand-tinted gradient.
/// Snowy-glass focus border/glow like everywhere on Home.
private struct PlatformTile: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion
    let platform: HomeView.PlatformCollection
    @State private var drifting = false

    private var artwork: MetaPreview? {
        platform.series.first { $0.background != nil }
            ?? platform.series.first
            ?? platform.movies.first
    }

    private var tint: Color {
        switch platform.id {
        case "netflix": return Color(red: 0.72, green: 0.05,
                                     blue: 0.08)
        case "max": return Color(red: 0.10, green: 0.16,
                                 blue: 0.72)
        case "apple": return Color(red: 0.16, green: 0.16,
                                   blue: 0.20)
        case "disney": return Color(red: 0.05, green: 0.18,
                                    blue: 0.55)
        case "prime": return Color(red: 0.02, green: 0.42,
                                   blue: 0.62)
        case "shahid": return Color(red: 0.00, green: 0.48,
                                    blue: 0.42)
        case "osn": return Color(red: 0.42, green: 0.10,
                                 blue: 0.62)
        case "paramount": return Color(red: 0.02, green: 0.28,
                                       blue: 0.72)
        default: return Color(red: 0.22, green: 0.22,
                              blue: 0.30)
        }
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let artwork {
                PosterImage(
                    urlString: artwork.background
                        ?? artwork.poster,
                    title: platform.name, kind: .backdrop,
                    fallbackURLString: artwork.poster,
                    maxPixelSize: 900)
                    .frame(width: 440, height: 250)
                    .scaleEffect(drifting && !reduceMotion
                                 ? 1.14 : 1.02)
                    .offset(x: drifting && !reduceMotion
                            ? -14 : 14,
                            y: drifting && !reduceMotion
                            ? -6 : 6)
            } else {
                // Static gradient (gradient points do not
                // animate); the shine sweep above it is the
                // moving part on fallback tiles.
                LinearGradient(
                    colors: [tint,
                             tint.opacity(0.35),
                             Color.black.opacity(0.85)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing)
                    .frame(width: 440, height: 250)
            }
            LinearGradient(
                colors: [.clear,
                         Color.black.opacity(0.82)],
                startPoint: .center, endPoint: .bottom)
                .frame(width: 440, height: 250)
            // Moving shine sweep.
            LinearGradient(
                colors: [.clear,
                         Color.white.opacity(0.16),
                         .clear],
                startPoint: .leading, endPoint: .trailing)
                .frame(width: 220, height: 250)
                .rotationEffect(.degrees(18))
                .offset(x: drifting && !reduceMotion
                        ? 330 : -330)
                .allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 6) {
                Text(platform.name)
                    .font(WamdaTypography.displayFont(
                        store.settings, size: 44,
                        weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(platform.detected
                     ? store.tr(
                        "مسلسلات المنصة",
                        "Series on this platform")
                     : store.tr(
                        "لا بيانات منصة من إضافاتك",
                        "No platform data from your add-ons"))
                    .font(WamdaTypography.font(
                        store.settings, size: 24,
                        weight: .semibold))
                    .foregroundColor(
                        Color.white.opacity(0.85))
                    .lineLimit(1)
            }
            .padding(.leading, 28)
            .padding(.trailing, 28)
            .padding(.bottom, 24)
            .frame(width: 440, alignment: .leading)
        }
        .frame(width: 440, height: 250)
        .clipShape(RoundedRectangle(
            cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24,
                             style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(
                                isFocused ? 0.95 : 0.22),
                            store.palette.focusRingColor
                                .opacity(isFocused
                                         ? 0.85 : 0.10)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    lineWidth: isFocused
                        ? store.palette.focusBorderWidth
                        : 1.5))
        .shadow(color: isFocused
                ? store.palette.focusGlowColor
                : Color.black.opacity(0.35),
                radius: isFocused ? 20 : 12, y: 5)
        .animation(.easeOut(duration: 0.2), value: isFocused)
        .onAppear { startDrift() }
        .onDisappear {
            // Stop the repeat-forever drift when the tile
            // leaves the hierarchy (row scrolled away / Home
            // covered): off-screen tiles kept animating.
            drifting = false
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced {
                drifting = false
            } else {
                startDrift()
            }
        }
    }

    private func startDrift() {
        guard !reduceMotion, !drifting else { return }
        withAnimation(.easeInOut(duration: 7)
            .repeatForever(autoreverses: true)) {
            drifting = true
        }
    }
}

/// Pressing a platform tile: that platform's series as a
/// poster grid (movies below, labelled, only when the
/// add-ons returned them too). Fallback tiles get the
/// honest explanation instead of invented titles. Posters
/// open the normal detail page; Menu dismisses the sheet.
private struct PlatformSeriesSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let platform: HomeView.PlatformCollection
    @FocusState private var focusedItemID: String?
    @FocusState private var closeFocused: Bool
    @State private var lastFocusedItemID: String?

    private var columns: [GridItem] {
        WamdaMetrics.posterGridColumns(store.settings)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    HStack(alignment: .top, spacing: 28) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(platform.name)
                            .font(WamdaTypography.displayFont(
                                store.settings, size: 60,
                                weight: .bold))
                            .foregroundColor(
                                store.palette.primaryText)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(WamdaTypography.font(
                                store.settings, size: 28))
                            .foregroundColor(
                                store.palette.secondaryText)
                            .lineLimit(4)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                    }
                    Spacer()
                    // Focusable way out, incl. fallback tiles
                    // with no posters at all.
                    Button {
                        dismiss()
                    } label: {
                        Text(store.tr("إغلاق", "Close"))
                            .font(WamdaTypography.font(
                                store.settings, size: 27,
                                weight: .semibold))
                            .foregroundColor(
                                store.palette.primaryText)
                            .lineLimit(1)
                            .padding(.horizontal, 32)
                            .frame(minHeight:
                                WamdaMetrics.chipMinHeight)
                            .frostedGlass(cornerRadius: 14)
                    }
                    .buttonStyle(WamdaFocusButtonStyle(
                        cornerRadius: 14, scale: 1.06))
                    .focused($closeFocused)
                    }
                    if !platform.series.isEmpty {
                        grid(platform.series)
                    }
                    if !platform.movies.isEmpty {
                        Text(store.tr("أفلام المنصة",
                                      "Movies on this platform"))
                            .font(WamdaTypography.font(
                                store.settings,
                                size: WamdaMetrics.rowTitleSize,
                                weight: .bold))
                            .foregroundColor(
                                store.palette.primaryText)
                            .lineLimit(1)
                        grid(platform.movies)
                    }
                }
                .padding(.horizontal, 90)
                .padding(.vertical, 60)
                .frame(maxWidth: .infinity,
                       alignment: .leading)
            }
            .background(store.palette.background
                .ignoresSafeArea())
            .navigationDestination(for: MetaPreview.self) {
                meta in
                DetailView(preview: meta)
            }
            .onChange(of: focusedItemID) { _, newValue in
                if let newValue {
                    lastFocusedItemID = newValue
                }
            }
            .onAppear {
                // Default focus: last poster (detail return),
                // else first poster, else Close.
                Task { @MainActor in
                    let all = platform.series + platform.movies
                    if let lastFocusedItemID,
                       all.contains(where: {
                           $0.typeScopedID == lastFocusedItemID
                       }) {
                        focusedItemID = lastFocusedItemID
                    } else if let first = all.first {
                        focusedItemID = first.typeScopedID
                    } else {
                        closeFocused = true
                    }
                }
            }
        }
    }

    private var subtitle: String {
        if !platform.detected {
            return store.tr(
                "إضافاتك الحالية لا تعرض كتالوجًا أو بيانات لهذه المنصة، فلا توجد مسلسلات مؤكدة لعرضها هنا. أضف إضافة بيانات تعرض كتالوجات المنصات (مثل Netflix) وستظهر مسلسلاتها هنا تلقائيًا.",
                "Your current add-ons expose no catalog or metadata for this platform, so there are no confirmed series to show. Add a metadata add-on that declares platform catalogs (e.g. Netflix) and its series will appear here automatically.")
        }
        if platform.series.isEmpty {
            return store.tr(
                "إضافاتك أعادت أفلامًا لهذه المنصة فقط، بدون مسلسلات.",
                "Your add-ons returned movies for this platform only, no series.")
        }
        return store.tr("مسلسلات المنصة من كتالوجات إضافاتك",
                        "Series from your add-ons' catalogs")
    }

    private func grid(_ items: [MetaPreview]) -> some View {
        LazyVGrid(columns: columns, alignment: .leading,
                  spacing: 36) {
            ForEach(items, id: \.typeScopedID) { meta in
                NavigationLink(value: meta) {
                    PosterCard(meta: meta)
                }
                .buttonStyle(WamdaPosterFocusButtonStyle())
                .focused($focusedItemID,
                         equals: meta.typeScopedID)
            }
        }
        .focusSection()
    }
}
