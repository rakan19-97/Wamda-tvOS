import SwiftUI

/// Home screen: full-screen rotating hero + configurable rows.
/// Row order/visibility/custom rows come from settings; catalog rows
/// are fetched from the user's installed add-ons. Continue Watching
/// is always the first row.
///
/// Bug 33 (adding to My List left Home showing only that movie):
/// catalog rows only existed if `ensureCatalogRows` ran at import
/// time, so add-ons arriving via account sync (or old settings) had
/// no catalog rows at all — Home was just Continue/My List/smart
/// rows. `visibleRows` now synthesizes any missing catalog rows from
/// the enabled add-ons, local rows (My List etc.) refresh instantly
/// when the list changes, and a failed catalog fetch keeps the
/// previously loaded items instead of blanking the row.
struct HomeView: View {
    /// Launch-only initial-focus claim, owned by RootView so
    /// returning to Home from another section does not yank
    /// focus out of the chrome.
    @Binding var initialFocusClaimed: Bool
    @EnvironmentObject private var store: AppStore
    @Environment(\.wamdaLeadingChromeInset)
    private var leadingChromeInset
    @State private var rowItems: [String: [MetaPreview]] = [:]
    @State private var isLoadingCatalogs = false
    @State private var catalogsLoadedOnce = false
    @State private var loadError: String?
    @State private var recommendations: [MetaPreview] = []
    @State private var recommendationsLoaded = false
    // Poster-focus trailer preview (hero area)
    @State private var previewItem: MetaPreview?
    /// Origin-style hero follows the focused poster.
    @State private var focusedItem: MetaPreview?
    /// Last focused poster (survives detail navigation).
    @State private var lastPosterID: String?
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
    /// Focus on the hero banner pauses rotation so the title
    /// never changes under the user's cursor (left/right moves
    /// it manually instead), and resting there starts the muted
    /// trailer preview (same delay as poster focus).
    @FocusState private var heroFocused: Bool
    /// Tonight button focus (pauses rotation, no preview).
    @FocusState private var tonightFocused: Bool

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

    /// 5-10 hero candidates, round-robin across the loaded
    /// catalog rows (backdrop preferred) so rotation is not just
    /// the first row's first ten titles.
    private var heroCandidates: [MetaPreview] {
        var seen = Set<String>()
        var withBackdrop: [MetaPreview] = []
        var rest: [MetaPreview] = []
        let catalogRows = visibleRows.filter { $0.kind == .catalog }
        let maxDepth = catalogRows
            .map { rowItems[$0.id]?.count ?? 0 }.max() ?? 0
        for depth in 0..<maxDepth {
            for row in catalogRows {
                guard let items = rowItems[row.id],
                      depth < items.count else { continue }
                let item = items[depth]
                guard !item.isAnimeLike,
                      seen.insert(item.id).inserted else { continue }
                if item.background != nil {
                    withBackdrop.append(item)
                } else {
                    rest.append(item)
                }
            }
            if withBackdrop.count >= 10 { break }
        }
        for item in recommendations
        where !item.isAnimeLike && seen.insert(item.id).inserted {
            rest.append(item)
        }
        let picked = Array((withBackdrop + rest).prefix(10))
        if !picked.isEmpty { return picked }
        for row in visibleRows {
            if let first = rowItems[row.id]?.first(where: { !$0.isAnimeLike }) { return [first] }
        }
        return []
    }

    private var displayedHero: MetaPreview? {
        if let previewItem, previewTrailer != nil { return previewItem }
        if let focusedItem { return focusedItem }
        let candidates = heroCandidates
        guard !candidates.isEmpty else { return nil }
        return candidates[heroIndex % candidates.count]
    }

    private var rotationPaused: Bool {
        focusedItem != nil || heroFocused || tonightFocused
            || previewTrailer != nil || heroCandidates.count < 2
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
        store.addons.map {
            "\($0.manifestURL):\($0.isEnabled ? 1 : 0)"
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
                    LazyVStack(alignment: .leading, spacing: 48) {
                        if store.settings.showHeroBanner,
                           let hero = displayedHero {
                            heroBanner(hero)
                        }
                        tonightButton
                        if let loadError {
                            Text(loadError)
                                .font(WamdaTypography.font(
                                    store.settings, size: 27))
                                .foregroundColor(.red)
                                .lineLimit(3)
                                .padding(.leading,
                                         90 + leadingChromeInset)
                                .padding(.trailing, 90)
                        }
                        ForEach(visibleRows) { row in
                            let items = store.kidsFiltered(
                                rowItems[row.id] ?? [])
                            // Empty rows (smart, catalog, My List…)
                            // hide instead of showing empty boxes;
                            // catalog rows appear as they load.
                            if !items.isEmpty {
                                PosterRow(
                                    title: rowTitle(row),
                                    items: items,
                                    onFocusItem: handlePosterFocus,
                                    restoreFocusID: lastPosterID)
                            }
                        }
                        if !recommendations.isEmpty {
                            PosterRow(
                                title: store.tr(
                                    "مقترح لك من Trakt",
                                    "Recommended by Trakt"),
                                items: store.kidsFiltered(
                                    recommendations),
                                onFocusItem: handlePosterFocus,
                                restoreFocusID: lastPosterID)
                        }
                        if isLoadingCatalogs && rowItems.isEmpty {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 60)
                        } else if catalogsLoadedOnce
                            && rowItems.values.allSatisfy({ $0.isEmpty })
                            && recommendations.isEmpty {
                            // Add-ons exist but no catalog content
                            // arrived (item 18): say so AND offer
                            // a focusable retry that rebuilds the
                            // rows from the enabled add-ons, plus
                            // a jump to add-on management.
                            VStack(alignment: .leading, spacing: 28) {
                                Text(store.tr(
                                    "ما وصل محتوى من إضافاتك بعد. تأكد أن الإضافة مفعّلة، أو جرّب تحديثها من قسم الإضافات.",
                                    "No content arrived from your add-ons yet. Check the add-on is enabled, or refresh it in the Add-ons section."))
                                    .font(WamdaTypography.font(
                                        store.settings, size: 28))
                                    .foregroundColor(
                                        store.palette.secondaryText)
                                    .lineLimit(4)
                                    .fixedSize(horizontal: false,
                                               vertical: true)
                                HStack(spacing: 24) {
                                    Button {
                                        reloadToken += 1
                                    } label: {
                                        Label(store.tr(
                                            "إعادة المحاولة", "Retry"),
                                            systemImage:
                                                "arrow.clockwise")
                                            .font(WamdaTypography.font(
                                                store.settings,
                                                size: 28,
                                                weight: .bold))
                                            .foregroundColor(
                                                store.palette
                                                    .primaryText)
                                            .lineLimit(1)
                                            .padding(.horizontal, 34)
                                            .padding(.vertical, 16)
                                            .background(
                                                store.palette.surface)
                                            .cornerRadius(16)
                                    }
                                    .buttonStyle(WamdaFocusButtonStyle(
                                        cornerRadius: 16, scale: 1.06))
                                    Button {
                                        store.requestedSettingsSection
                                            = "addons"
                                        store.requestedAppSection
                                            = "settings"
                                    } label: {
                                        Label(store.tr(
                                            "قسم الإضافات", "Add-ons"),
                                            systemImage:
                                                "puzzlepiece.extension.fill")
                                            .font(WamdaTypography.font(
                                                store.settings,
                                                size: 28,
                                                weight: .bold))
                                            .foregroundColor(
                                                store.palette
                                                    .primaryText)
                                            .lineLimit(1)
                                            .padding(.horizontal, 34)
                                            .padding(.vertical, 16)
                                            .background(
                                                store.palette.surface)
                                            .cornerRadius(16)
                                    }
                                    .buttonStyle(WamdaFocusButtonStyle(
                                        cornerRadius: 16, scale: 1.06))
                                    Spacer(minLength: 0)
                                }
                            }
                            .padding(.leading, 90 + leadingChromeInset)
                            .padding(.trailing, 90)
                            .focusSection()
                        }
                    }
                    // No hero (still loading / banner off): keep
                    // the Tonight pill clear of the top chrome
                    // (60 margin + 76 bar + 32 gap; beside the
                    // sidebar only the 60 top margin applies).
                    .padding(.top, noHeroTopPadding)
                    .padding(.bottom, 60)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Banner artwork runs edge-to-edge under the
                // chrome; rows/text carry their own insets.
                .ignoresSafeArea()
                .focusSection()
            }
        }
        .task(id: catalogLoadSignature) {
            loadLocalRows()
            await loadCatalogRows()
        }
        .onAppear {
            // Returning to Home with add-ons installed but no
            // catalog content (item 18): regenerate the rows
            // instead of sitting on the empty message forever.
            // Throttled so detail-page returns don't refetch.
            if catalogsLoadedOnce, !store.enabledAddons.isEmpty,
               rowItems.values.allSatisfy({ $0.isEmpty }),
               Date().timeIntervalSince(lastCatalogAttempt) > 30 {
                reloadToken += 1
            }
        }
        .task(id: localRowsSignature) {
            loadLocalRows()
        }
        .task(id: "\(rotationPaused)|\(heroManualToken)") {
            // Rotate the hero every ~6 seconds; the task restarts
            // (paused) whenever focus enters the hero/posters,
            // and the timer resets after a manual left/right
            // banner move.
            guard !rotationPaused else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.8)) {
                    heroIndex += 1
                }
            }
        }
        .onChange(of: displayedHero?.id) { _, heroID in
            claimInitialFocusIfNeeded(heroID: heroID)
        }
        .onAppear {
            // Banner off at launch: the Tonight pill is the
            // sensible landing spot (first row is one move
            // down); claim it so a later banner enable does
            // not yank focus out of the chrome.
            if !initialFocusClaimed,
               !store.settings.showHeroBanner,
               !store.enabledAddons.isEmpty {
                initialFocusClaimed = true
                tonightFocused = true
            }
        }
        .sheet(isPresented: $showTonight) {
            TonightView().environmentObject(store)
        }
        .onDisappear { stopPreview() }
        .onChange(of: heroFocused) { _, focused in
            // Resting on the hero banner previews the displayed
            // hero's trailer; leaving stops it. (Poster focus is
            // handled by handlePosterFocus and wins while active.)
            if focused {
                if focusedItem == nil, let hero = displayedHero {
                    schedulePreview(for: hero)
                }
            } else if focusedItem == nil {
                stopPreview()
            }
        }
        .task {
            // Refresh Trakt progress (incl. Infuse) when entering Home;
            // throttled inside TraktService.
            await store.trakt.pullSync()
            loadLocalRows()
            await loadRecommendations()
        }
    }

    /// «وش أشوف الليلة؟» — centered glass pill with a clearly
    /// visible focus ring + scale (item 8).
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
                    .foregroundColor(store.palette.primaryText)
                    .lineLimit(1)
                    .padding(.horizontal, 38)
                    .padding(.vertical, 18)
                    .background(
                        Capsule(style: .continuous)
                            .fill(.ultraThinMaterial.opacity(0.72)))
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color.white.opacity(0.28),
                                    lineWidth: 1.5))
            }
            .buttonStyle(WamdaFocusButtonStyle(
                cornerRadius: 40, scale: 1.07))
            .focused($tonightFocused)
            Spacer(minLength: 0)
        }
        .padding(.leading, leadingChromeInset)
        .padding(.horizontal, 90)
    }

    /// Full-screen hero: backdrop edge-to-edge under the chrome
    /// (full 1080pt first screen; rows below on scroll), title /
    /// meta / synopsis overlaid on a bottom gradient. The whole
    /// banner is ONE focusable link: Select opens the title,
    /// left/right switches banner title manually (rotation
    /// pauses while focused and its timer resets on a manual
    /// move), up hands focus to the chrome, down to «وش أشوف
    /// الليلة». Long-press toggles قائمتي.
    private func heroBanner(_ meta: MetaPreview) -> some View {
        NavigationLink(value: meta) {
            ZStack(alignment: .bottomLeading) {
                PosterImage(urlString: meta.background ?? meta.poster,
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
                LinearGradient(
                    colors: [.clear,
                             store.palette.background.opacity(0.55),
                             store.palette.background],
                    startPoint: .center, endPoint: .bottom)
                    .frame(height: 1080)
                    .allowsHitTesting(false)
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
                    if let rating = meta.imdbRating {
                        RatingsChipsRow(ratings: [TitleRating(
                            source: .imdb,
                            display: String(format: "%.1f/10",
                                            rating.value))])
                    }
                    if let description = meta.description,
                       !description.isEmpty {
                        Text(description)
                            .font(WamdaTypography.font(
                                store.settings, size: 28))
                            .lineLimit(3)
                            .foregroundColor(
                                Color.white.opacity(0.88))
                            .frame(maxWidth: 1080,
                                   alignment: .leading)
                    }
                    HStack(spacing: 24) {
                        Label(store.tr("التفاصيل والتشغيل",
                                       "Details & Play"),
                              systemImage: "play.fill")
                            .font(WamdaTypography.font(
                                store.settings, size: 31,
                                weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 38)
                            .padding(.vertical, 18)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(.ultraThinMaterial
                                        .opacity(0.8)))
                            .overlay(
                                Capsule(style: .continuous)
                                    .stroke(Color.white.opacity(0.35),
                                            lineWidth: 1.5))
                        if store.isInMyList(metaID: meta.id) {
                            Label(store.tr("في قائمتي", "In My List"),
                                  systemImage: "bookmark.fill")
                                .font(WamdaTypography.font(
                                    store.settings, size: 28,
                                    weight: .semibold))
                                .foregroundColor(
                                    Color.white.opacity(0.9))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        // Manual-control hint + position dots.
                        if heroCandidates.count > 1 {
                            HStack(spacing: 10) {
                                Image(systemName:
                                    "chevron.left.chevron.right")
                                    .font(.system(size: 23,
                                                  weight: .semibold))
                                ForEach(heroCandidates.indices,
                                        id: \.self) { index in
                                    Circle()
                                        .fill(index == currentHeroIndex
                                              ? Color.white
                                              : Color.white
                                                .opacity(0.35))
                                        .frame(width: 10, height: 10)
                                }
                            }
                            .foregroundColor(
                                Color.white.opacity(0.85))
                            .padding(.trailing, 8)
                        }
                    }
                    .padding(.top, 8)
                }
                .padding(.leading, 90 + leadingChromeInset)
                .padding(.trailing, 90)
                .padding(.bottom, 60)
                .id(meta.id)
                .transition(.opacity)
            }
            .frame(maxWidth: .infinity)
            .animation(.easeInOut(duration: 0.8), value: meta.id)
        }
        .buttonStyle(WamdaFocusButtonStyle(cornerRadius: 0,
                                           scale: 1.0,
                                           ringInset: 8))
        .focused($heroFocused)
        .focusSection()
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
                        : store.tr("أضف لقائمتي", "Add to My List"),
                    systemImage: store.isInMyList(metaID: meta.id)
                        ? "bookmark.slash" : "bookmark")
            }
        }
    }

    private var currentHeroIndex: Int {
        let candidates = heroCandidates
        guard !candidates.isEmpty else { return 0 }
        if let displayed = displayedHero,
           let index = candidates.firstIndex(
            where: { $0.id == displayed.id }) {
            return index
        }
        return heroIndex % candidates.count
    }

    /// Top inset when no hero is on screen: clear of the
    /// 76-tall top/minimal bar at the 60 top margin (+32 gap),
    /// or just the 60 margin beside the sidebar.
    private var noHeroTopPadding: CGFloat {
        if store.settings.showHeroBanner, displayedHero != nil {
            return 0
        }
        return store.settings.navigationStyle == .sidebar
            ? 60 : 168
    }

    /// Launch landing: the first hero to load takes focus
    /// (instead of focus stranding on the Tonight pill that
    /// renders before catalogs arrive). Claimed once per
    /// launch via RootView's flag, and never over a restored
    /// poster position.
    private func claimInitialFocusIfNeeded(heroID: String?) {
        guard !initialFocusClaimed, heroID != nil,
              store.settings.showHeroBanner,
              lastPosterID == nil else { return }
        initialFocusClaimed = true
        heroFocused = true
    }

    /// Remote control of the banner while it holds focus:
    /// left/right = previous/next title (mirrored in RTL, where
    /// "next" is leftwards), up = chrome, down = Tonight pill.
    /// A manual move pauses auto-rotation (banner is focused)
    /// and resets its timer for when focus leaves.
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
            focusedItem = nil
            withAnimation(.easeInOut(duration: 0.5)) {
                heroIndex = next
            }
            heroManualToken += 1
            schedulePreview(for: candidates[next])
        case .up:
            NotificationCenter.default.post(
                name: .wamdaFocusChrome, object: nil)
        case .down:
            tonightFocused = true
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
                    .frame(maxWidth: 1200)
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
            .buttonStyle(WamdaFocusButtonStyle(cornerRadius: 18,
                                               scale: 1.06))
            Text("https://…/manifest.json")
                .font(.system(size: 24, design: .monospaced))
                .foregroundColor(store.palette.secondaryText)
                .lineLimit(1)
        }
        .padding(60)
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
        .padding(.horizontal, 90)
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
                .lineLimit(2)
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

    /// Poster-focus preview: focus resting on a poster for the
    /// configured delay (off/1/3/5 s, default 3) plays the trailer
    /// muted in the hero area (direct streams only; YouTube-only
    /// trailers simply don't preview). No history/Trakt pollution.
    /// Focusing a poster also pins the hero to it and pauses
    /// rotation; focus leaving the rows stops the preview and
    /// resumes rotation.
    private func handlePosterFocus(_ item: MetaPreview?) {
        if let item { lastPosterID = item.id }
        previewTask?.cancel()
        withAnimation(.easeInOut(duration: 0.35)) {
            focusedItem = item
        }
        guard let item else {
            stopPreview()
            return
        }
        schedulePreview(for: item)
    }

    /// Shared dwell timer for poster and hero focus. The trailer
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
        // swallow the reload for a newly added add-on.
        guard !store.enabledAddons.isEmpty else { return }
        isLoadingCatalogs = true
        lastCatalogAttempt = Date()
        defer {
            isLoadingCatalogs = false
            catalogsLoadedOnce = true
        }
        loadError = nil

        let configuredJobs = catalogJobs(
            for: visibleRows.filter { $0.kind == .catalog })
        await fetchCatalogJobs(configuredJobs)
        guard !Task.isCancelled else { return }

        let catalogItemsEmpty = visibleRows
            .filter { $0.kind == .catalog }
            .allSatisfy { (rowItems[$0.id] ?? []).isEmpty }
        if catalogItemsEmpty {
            let directRows = directCatalogRows()
            let directJobs = catalogJobs(for: directRows)
            if !directJobs.isEmpty {
                fallbackCatalogRows = directRows
                await fetchCatalogJobs(directJobs)
                guard !Task.isCancelled else { return }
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
    private func fetchCatalogJobs(_ jobs: [CatalogJob]) async {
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
                        // memory and focus time; Discover shows
                        // the full catalog.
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
                if Task.isCancelled {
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
