import SwiftUI

/// Home screen: full-screen banner + configurable poster rows.
///
/// Layout (2026-12-22): the banner artwork fills the whole
/// first screen (1920x1080) and extends BEHIND the first
/// poster row — the row overlaps it in the bottom quarter
/// (posters start ~y=824), the banner is never cut by the
/// row starting below it. Scrolling down moves banner and
/// rows together like one page.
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
    /// True while the splash or the «من يشاهد؟» picker owns
    /// focus: Home must not claim focus behind them. When it
    /// clears, the pending launch claim runs.
    var focusBlocked: Bool = false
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

    /// Every focusable stop on Home.
    enum HomeFocus: Hashable {
        case banner
        case tonight
        case onboarding
        case retry
        case poster(rowID: String, itemID: String)
    }

    /// One rendered poster row (non-empty rows only).
    private struct DisplayRow: Identifiable {
        let id: String
        let title: String
        let items: [MetaPreview]
    }

    private var displayRows: [DisplayRow] {
        // Defensive de-dup: duplicate row IDs (duplicate
        // catalog entries in a manifest, legacy row configs)
        // make ForEach drop/duplicate rows intermittently.
        var seenRowIDs = Set<String>()
        var rows = visibleRows.filter {
            seenRowIDs.insert($0.id).inserted
        }.compactMap { row -> DisplayRow? in
            let items = store.kidsFiltered(rowItems[row.id] ?? [])
            guard !items.isEmpty else { return nil }
            return DisplayRow(id: row.id, title: rowTitle(row),
                              items: items)
        }
        let recs = store.kidsFiltered(recommendations)
        if !recs.isEmpty {
            rows.append(DisplayRow(
                id: "row.trakt.recommendations",
                title: store.tr("مقترح لك من Trakt",
                                "Recommended by Trakt"),
                items: recs))
        }
        return rows
    }

    private var visibleRows: [HomeRowConfig] {
        var rows = store.settings.homeRows.filter { !$0.isHidden }
        // Existing installs may lack the smart rows; append missing
        // ones when their toggles are on.
        let existing = Set(rows.map(\.id))
        for builtIn in HomeRowConfig.builtIns()
        where builtIn.id.hasPrefix("row.smart.")
            && !existing.contains(builtIn.id) {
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
        let knownIDs = Set(rows.map(\.id))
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
        if fresh.map(\.id) != cachedHeroCandidates.map(\.id) {
            cachedHeroCandidates = fresh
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
                      seen.insert(item.id).inserted
                else { continue }
                picked.append(item)
                if picked.count >= 16 { break }
            }
            if picked.count >= 16 { break }
        }
        for item in recommendations
        where Self.isBannerWorthy(item)
            && seen.insert(item.id).inserted {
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
        let type = item.type.lowercased()
        guard type == "movie" || type == "series" else {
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
        // Utility/junk entries («Delete all files» and kin):
        // matched against name + id, English and Arabic.
        let haystack = (item.name + " " + item.id).lowercased()
        let utilityMarkers = [
            "delete", "remove all", "clear cache", "clear all",
            "all files", "configure", "configuration",
            "settings", "login", "log in", "sign in", "logout",
            "install", "uninstall", "refresh", "reset",
            "حذف", "مسح", "إعدادات", "اعدادات", "تسجيل الدخول",
            "تحديث الإضافة", "كل الملفات",
        ]
        return !utilityMarkers.contains { haystack.contains($0) }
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
        focus != nil || previewTrailer != nil
            || heroCandidates.count < 2
            || !store.settings.showHeroBanner
    }

    /// Changes whenever My List / continue-watching / profile change,
    /// so local rows refresh without refetching catalogs.
    private var localRowsSignature: String {
        let profile = store.activeProfile
        return "\(store.activeProfileID)|\(profile.library.count)"
            + "|\(profile.watchlist.count)"
            + "|\(profile.continueItems.count)"
            + "|\(profile.collections.count)"
    }

    /// Reload catalogs when add-ons are added/removed/ENABLED
    /// or DISABLED (the old signature only watched manifest
    /// URLs, so toggling an add-on never regenerated Home
    /// rows), when the row configuration changes, on profile
    /// switch, and on explicit retry.
    private var catalogLoadSignature: String {
        // Manifest identity included: a placeholder manifest
        // restored by re-fetch (same URL, same enabled flag)
        // must reload catalogs, or Home stayed empty after
        // persistence recovery until the next launch.
        store.addons.map {
            "\($0.manifestURL):\($0.isEnabled ? 1 : 0)"
                + ":\($0.manifest.id)"
                + ":\($0.manifest.catalogs?.count ?? 0)"
        }.joined(separator: ",")
            + "|\(store.activeProfileID)|\(reloadToken)|"
            + store.settings.homeRows.map {
                "\($0.id):\($0.isHidden ? 1 : 0)"
            }.joined(separator: ",")
    }

    var body: some View {
        Group {
            if store.enabledAddons.isEmpty {
                onboardingCard
                    .padding(.leading, leadingChromeInset)
                    .padding(.top, 60)
                    .padding(.bottom, 60)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 36) {
                        if let hero = displayedHero {
                            heroBanner(hero)
                        }
                        if displayRows.isEmpty {
                            // No rows yet (loading) or none at
                            // all: Tonight stays reachable at
                            // the top instead of vanishing.
                            tonightButton
                        }
                        ForEach(Array(displayRows.enumerated()),
                                id: \.element.id) { index, row in
                            HomePosterRow(
                                rowID: row.id,
                                title: row.title,
                                items: row.items,
                                focus: $focus)
                            // First row overlaps the banner's
                            // bottom quarter: banner is 1080
                            // tall, row top lands at y=740 and
                            // its posters at ~y=824, over the
                            // artwork (which runs behind them
                            // to the bottom edge, uncut).
                            .padding(.top, index == 0
                                     && displayedHero != nil
                                     ? -376 : 0)
                            if index == 0 {
                                // Below the first row, never
                                // between banner and posters:
                                // banner-down goes straight to
                                // the first poster.
                                tonightButton
                            }
                        }
                        if let loadError, displayRows.isEmpty {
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
                            && recommendations.isEmpty {
                            emptyCatalogState
                        }
                    }
                    // No banner (loading / banner off / no
                    // worthy candidate): keep Tonight and the
                    // rows clear of the top chrome (60 margin
                    // + 76 bar + 32 gap; beside the sidebar
                    // only the 60 top margin applies).
                    .padding(.top, displayedHero == nil
                             ? noHeroTopPadding : 0)
                    .padding(.bottom, 60)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Banner artwork runs edge-to-edge under the
                // chrome; rows/text carry their own insets.
                .ignoresSafeArea()
            }
        }
        .task(id: catalogLoadSignature) {
            loadLocalRows()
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
        .task {
            // Refresh Trakt progress (incl. Infuse) when entering Home;
            // throttled inside TraktService.
            await store.trakt.pullSync()
            loadLocalRows()
            await loadRecommendations()
        }
        .onAppear {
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
                        if focus == nil {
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
            refreshHeroCandidates()
            claimInitialFocusIfNeeded()
        }
        .onChange(of: rowItems) { _, _ in
            refreshHeroCandidates()
        }
        .onChange(of: recommendations) { _, _ in
            refreshHeroCandidates()
        }
        .onChange(of: store.settings.language) { _, _ in
            refreshHeroCandidates()
        }
        .onDisappear {
            // Pushed page (or section switch, which destroys
            // this view anyway): remember where focus was.
            awaitingReturn = lastHomeFocus != nil
            stopPreview()
        }
        .onChange(of: focus) { _, newFocus in
            if let newFocus {
                lastHomeFocus = newFocus
                // Single owner: RootView resigns chrome
                // focus now that Home holds it.
                NotificationCenter.default.post(
                    name: .wamdaHomeClaimedFocus, object: nil)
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
        .onChange(of: displayedHero?.id) { _, _ in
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
            // Chrome / launch picker took focus.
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
                Spacer(minLength: 0)
            }
        }
        .padding(.leading, 90 + leadingChromeInset)
        .padding(.trailing, 90)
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
    ///     gradient filling the whole 1080-tall first screen,
    ///     extending BEHIND the first poster row that overlaps
    ///     its bottom quarter. Never cut, never a focus trap.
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
                    .frame(height: 1080)
                    .id(meta.id)
                    .transition(.opacity)
                if previewItem?.id == meta.id,
                   let trailer = previewTrailer,
                   let url = trailer.url.flatMap(URL.init(string:)) {
                    TrailerPreviewView(url: url,
                                       headers: trailer.requestHeaders)
                        .frame(maxWidth: .infinity)
                        .frame(height: 1080)
                        .transition(.opacity)
                }
                // Readability gradient: clear at the top (art
                // shows under the glass nav), deepening toward
                // the info block and the overlapping row, but
                // the artwork itself runs to the bottom edge.
                // Fades into the THEME background (it used to
                // fade to hard-coded black in every theme).
                LinearGradient(
                    colors: [.clear,
                             Color.black.opacity(0.18),
                             store.palette.background.opacity(0.72),
                             store.palette.background.opacity(0.96)],
                    startPoint: .top, endPoint: .bottom)
                    .frame(height: 1080)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 1080)
            .allowsHitTesting(false)
            .animation(.easeInOut(duration: 0.8), value: meta.id)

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
            .frame(height: 572)
            .padding(.top, 148)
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
        .frame(height: 1080)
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
                Text(meta.type == "series"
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
                    .lineLimit(3)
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
        .id(meta.id)
        .transition(.opacity)
        .scaleEffect(focus == .banner ? 1.02 : 1.0,
                     anchor: .bottomLeading)
        .animation(.easeOut(duration: 0.2), value: focus)
        .animation(.easeInOut(duration: 0.8), value: meta.id)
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
        store.settings.navigationStyle == .sidebar ? 60 : 168
    }

    /// Default focus: launch (or splash finish) lands on the
    /// banner; with no banner, on the first poster; with no
    /// content, on Tonight/retry/onboarding. Claimed once
    /// per launch (RootView's flag) or once per splash, and
    /// never over a restored detail-return position.
    private func claimInitialFocusIfNeeded() {
        guard !focusBlocked,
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
        } else if let firstRow = displayRows.first,
                  let firstItem = firstRow.items.first {
            // Only once catalogs settled, so a late banner
            // still wins the launch landing.
            target = catalogsLoadedOnce
                ? HomeFocus.poster(rowID: firstRow.id,
                                   itemID: firstItem.id)
                : nil
        } else if catalogsLoadedOnce {
            target = .retry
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
            } else if attempt < 10, !focusBlocked {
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

    /// The restore target, validated against what is actually
    /// on screen now (a title removed from قائمتي on its
    /// detail page must not strand focus on a missing poster).
    private func validatedRestoreTarget() -> HomeFocus? {
        switch lastHomeFocus {
        case .banner:
            return displayedHero != nil
                ? .banner : firstPosterFocus()
        case .poster(let rowID, let itemID):
            let exists = displayRows.contains { row in
                row.id == rowID
                    && row.items.contains { $0.id == itemID }
            }
            return exists
                ? .poster(rowID: rowID, itemID: itemID)
                : (displayedHero != nil
                   ? .banner : firstPosterFocus())
        case .tonight, .onboarding, .retry:
            return lastHomeFocus
        case nil:
            return nil
        }
    }

    private func firstPosterFocus() -> HomeFocus? {
        guard let firstRow = displayRows.first,
              let firstItem = firstRow.items.first
        else { return nil }
        return .poster(rowID: firstRow.id, itemID: firstItem.id)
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
            focus = nil
            NotificationCenter.default.post(
                name: .wamdaFocusChrome, object: nil)
        case .down:
            focus = firstPosterFocus() ?? .tonight
        @unknown default:
            break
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

    private func rowTitle(_ row: HomeRowConfig) -> String {
        switch row.kind {
        case .continueWatching: return store.tr("أكمل المشاهدة", "Continue Watching")
        case .library: return store.tr("قائمتي", "My List")
        case .smartTopRated:
            return store.tr("أعلى تقييم في قائمتي",
                            "Highest Rated in My List")
        case .smartUnwatched:
            return store.tr("لم أشاهده بعد", "Not Watched Yet")
        case .smartNewThisWeek:
            return store.tr("جديد هذا الأسبوع", "New This Week")
        case .catalog, .collection: return row.title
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
        if previewItem?.id == item.id, previewTrailer != nil {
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
            guard !Task.isCancelled else { return }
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
        let recs = await store.trakt.fetchRecommendations(limit: 14)
        guard !recs.isEmpty else { return }
        let client = AddonClient()
        var resolved: [MetaPreview] = []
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
            resolved.append(preview)
        }
        recommendations = resolved
    }

    /// Local rows (Continue / My List / smart / collections) from
    /// profile data only — synchronous and cheap, safe to re-run on
    /// every My List change. Catalog rows are untouched here, so
    /// adding a movie can never blank them (bug 33).
    private func loadLocalRows() {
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
                    guard seen.insert(item.metaID).inserted else { continue }
                    items.append(MetaPreview(
                        id: item.metaID, type: item.type,
                        name: item.name, poster: item.poster))
                }
                for item in store.activeProfile.library
                where (store.activeProfile.progress[item.metaID] ?? 0) > 0 {
                    guard seen.insert(item.metaID).inserted else { continue }
                    items.append(MetaPreview(
                        id: item.metaID, type: item.type,
                        name: item.name, poster: item.poster))
                }
                rowItems[row.id] = items
            case .library:
                rowItems[row.id] = store.myListItems.map {
                    MetaPreview(id: $0.metaID, type: $0.type,
                                name: $0.name, poster: $0.poster,
                                background: $0.background)
                }
            case .smartTopRated:
                rowItems[row.id] = store.myListItems
                    .filter { ($0.rating ?? 0) > 0 }
                    .sorted { ($0.rating ?? 0) > ($1.rating ?? 0) }
                    .prefix(20)
                    .map {
                        MetaPreview(id: $0.metaID, type: $0.type,
                                    name: $0.name, poster: $0.poster,
                                    background: $0.background)
                    }
            case .smartUnwatched:
                rowItems[row.id] = store.myListItems.filter { item in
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
                rowItems[row.id] = store.myListItems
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
                rowItems[row.id] = (collection?.items ?? []).map {
                    MetaPreview(id: $0.metaID, type: $0.type,
                                name: $0.name, poster: $0.poster)
                }
            case .catalog:
                break // fetched in loadCatalogRows
            }
        }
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

        let configuredJobs = catalogJobs(
            for: visibleRows.filter { $0.kind == .catalog })
        await fetchCatalogJobs(configuredJobs,
                               generation: generation)
        guard !Task.isCancelled,
              generation == catalogLoadGeneration else {
            return
        }

        let catalogItemsEmpty = visibleRows
            .filter { $0.kind == .catalog }
            .allSatisfy { (rowItems[$0.id] ?? []).isEmpty }
        if catalogItemsEmpty {
            let directRows = directCatalogRows()
            let directJobs = catalogJobs(for: directRows)
            if !directJobs.isEmpty {
                fallbackCatalogRows = directRows
                await fetchCatalogJobs(directJobs,
                                       generation: generation)
                guard !Task.isCancelled,
                      generation == catalogLoadGeneration else {
                    return
                }
            }
        }
        publishCatalogItems()
    }

    /// Rows for every bare-loadable catalog of every enabled
    /// add-on, keyed exactly like `synthesizedCatalogRows` so
    /// they de-duplicate against configured rows.
    private func directCatalogRows() -> [HomeRowConfig] {
        var rows: [HomeRowConfig] = []
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? [] {
                let requiresExtra = catalog.extra?.contains {
                    $0.isRequired == true
                } ?? false
                if requiresExtra { continue }
                rows.append(HomeRowConfig(
                    id: "catalog|\(addon.manifestURL)"
                        + "|\(catalog.type)|\(catalog.id)",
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
        rows.compactMap { row in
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
        let client = AddonClient()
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
                                Array(items.prefix(60)), nil)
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
                    if !items.isEmpty
                        || (rowItems[rowID] ?? []).isEmpty {
                        rowItems[rowID] = items
                    }
                } else {
                    if rowItems[rowID] == nil {
                        rowItems[rowID] = []
                    }
                    if firstError == nil { firstError = error }
                }
                publishCatalogItems()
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
        store.publishHomeCatalogItems(items)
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
    @FocusState.Binding var focus: HomeView.HomeFocus?

    init(rowID: String, title: String, items: [MetaPreview],
         focus: FocusState<HomeView.HomeFocus?>.Binding) {
        self.rowID = rowID
        self.title = title
        // Stable, unique IDs: add-on catalogs sometimes repeat
        // a title; duplicate ForEach IDs cause disappearing
        // cells and focus jumps, so de-duplicate once here.
        var seen = Set<String>()
        self.items = Array(items.filter {
            seen.insert($0.id).inserted
        }.prefix(60))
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
                    ForEach(items) { meta in
                        NavigationLink(value: meta) {
                            // No morph (item 3): the focused
                            // poster stays a full portrait
                            // poster, scale + glass only.
                            PosterCard(meta: meta)
                        }
                        .buttonStyle(
                            WamdaScaleFocusButtonStyle(
                                scale: 1.06,
                                glassBorder: false))
                        .focused($focus, equals: .poster(
                            rowID: rowID, itemID: meta.id))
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
}
