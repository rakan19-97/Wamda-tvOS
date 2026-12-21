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
    @EnvironmentObject private var store: AppStore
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
    @State private var previewTrailer: AddonStream?
    @State private var previewTask: Task<Void, Never>?
    @State private var showTonight = false
    // Hero rotation
    @State private var heroIndex = 0
    /// Focus anywhere in the hero actions pauses rotation so the
    /// title never changes under the user's cursor, and resting
    /// there starts the muted trailer preview (same delay as
    /// poster focus).
    @FocusState private var heroActionsFocused: Bool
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

    /// 5–10 hero candidates from the loaded catalog rows (backdrop
    /// preferred), falling back to recommendations / any row item.
    private var heroCandidates: [MetaPreview] {
        var seen = Set<String>()
        var withBackdrop: [MetaPreview] = []
        var rest: [MetaPreview] = []
        for row in visibleRows where row.kind == .catalog {
            for item in rowItems[row.id] ?? [] {
                guard seen.insert(item.id).inserted else { continue }
                if item.background != nil {
                    withBackdrop.append(item)
                } else {
                    rest.append(item)
                }
            }
        }
        for item in recommendations
        where seen.insert(item.id).inserted {
            rest.append(item)
        }
        let picked = Array((withBackdrop + rest).prefix(10))
        if !picked.isEmpty { return picked }
        for row in visibleRows {
            if let first = rowItems[row.id]?.first { return [first] }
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
        focusedItem != nil || heroActionsFocused || tonightFocused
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

    var body: some View {
        Group {
            if store.enabledAddons.isEmpty {
                onboardingCard
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 44) {
                        if store.settings.showHeroBanner,
                           let hero = displayedHero {
                            heroBanner(hero)
                        }
                        tonightButton
                        if let loadError {
                            Text(loadError)
                                .foregroundColor(.red)
                                .lineLimit(3)
                                .padding(.horizontal, 60)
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
                                    onFocusItem: handlePosterFocus)
                            }
                        }
                        if !recommendations.isEmpty {
                            PosterRow(
                                title: store.tr(
                                    "مقترح لك من Trakt",
                                    "Recommended by Trakt"),
                                items: store.kidsFiltered(
                                    recommendations),
                                onFocusItem: handlePosterFocus)
                        }
                        if isLoadingCatalogs && rowItems.isEmpty {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 60)
                        } else if catalogsLoadedOnce
                            && rowItems.values.allSatisfy({ $0.isEmpty })
                            && recommendations.isEmpty {
                            Text(store.tr(
                                "ما وصل محتوى من إضافاتك بعد. تأكد أن الإضافة مفعّلة، أو جرّب تحديثها من قسم الإضافات.",
                                "No content arrived from your add-ons yet. Check the add-on is enabled, or refresh it in the Add-ons section."))
                                .font(.system(size: 28))
                                .foregroundColor(
                                    store.palette.secondaryText)
                                .padding(.horizontal, 60)
                        }
                    }
                    .padding(.bottom, 60)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .focusSection()
            }
        }
        .task(id: store.addons.map(\.manifestURL).joined(separator: ",")
              + "|\(store.activeProfileID)") {
            loadLocalRows()
            await loadCatalogRows()
        }
        .task(id: localRowsSignature) {
            loadLocalRows()
        }
        .task(id: rotationPaused) {
            // Rotate the hero every ~6 seconds; the task restarts
            // (paused) whenever focus enters the hero/posters.
            guard !rotationPaused else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.8)) {
                    heroIndex += 1
                }
            }
        }
        .sheet(isPresented: $showTonight) {
            TonightView().environmentObject(store)
        }
        .onDisappear { stopPreview() }
        .onChange(of: heroActionsFocused) { _, focused in
            // Resting on the hero actions previews the displayed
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

    private var tonightButton: some View {
        HStack(spacing: 24) {
            Button {
                showTonight = true
            } label: {
                Label(store.tr("وش أشوف الليلة؟", "What Tonight?"),
                      systemImage: "moon.stars.fill")
                    .font(.system(size: 30, weight: .bold))
                    .lineLimit(1)
                    .padding(.horizontal, 30)
                    .padding(.vertical, 16)
                    .background(store.palette.surface)
                    .cornerRadius(16)
            }
            .buttonStyle(WamdaFocusButtonStyle(cornerRadius: 16,
                                               scale: 1.03))
            .foregroundColor(store.palette.accent)
            .focused($tonightFocused)
            Spacer()
        }
        .padding(.horizontal, 60)
    }

    /// Full-screen hero: backdrop is edge-to-edge and full height
    /// (1080pt first screen; rows live below on scroll),
    /// title/meta/actions overlaid on a bottom gradient. The
    /// backdrop and text crossfade when rotation or poster focus
    /// changes the title; the actions are the focus targets (no
    /// whole-hero zoom).
    private func heroBanner(_ meta: MetaPreview) -> some View {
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
                    .font(.system(size: 76, weight: .bold,
                                  design: store.settings.fontChoice.design))
                    .foregroundColor(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: 1300, alignment: .leading)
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
                .font(.system(size: 28, weight: .semibold))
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
                        .font(.system(size: 28))
                        .lineLimit(3)
                        .foregroundColor(Color.white.opacity(0.85))
                        .frame(maxWidth: 1150, alignment: .leading)
                }
                HStack(spacing: 24) {
                    NavigationLink(value: meta) {
                        Label(store.tr("التفاصيل والتشغيل",
                                       "Details & Play"),
                              systemImage: "play.fill")
                            .font(.system(size: 31, weight: .bold))
                            .lineLimit(1)
                            .foregroundColor(.black)
                            .padding(.horizontal, 38)
                            .padding(.vertical, 18)
                            .background(store.palette.accent)
                            .cornerRadius(16)
                    }
                    .buttonStyle(WamdaFocusButtonStyle(
                        cornerRadius: 16, scale: 1.03))
                    .focused($heroActionsFocused)
                    Button {
                        store.toggleMyList(MediaCollection.Item(
                            metaID: meta.id, type: meta.type,
                            name: meta.name, poster: meta.poster,
                            year: meta.year?.value,
                            rating: meta.imdbRating?.value))
                        loadLocalRows()
                    } label: {
                        Label(store.isInMyList(metaID: meta.id)
                              ? store.tr("في قائمتي", "In My List")
                              : store.tr("أضف لقائمتي", "Add to My List"),
                              systemImage: store.isInMyList(metaID: meta.id)
                              ? "bookmark.fill" : "bookmark")
                            .font(.system(size: 31, weight: .bold))
                            .lineLimit(1)
                            .foregroundColor(.white)
                            .padding(.horizontal, 38)
                            .padding(.vertical, 18)
                            .background(.ultraThinMaterial)
                            .cornerRadius(16)
                    }
                    .buttonStyle(WamdaFocusButtonStyle(
                        cornerRadius: 16, scale: 1.03))
                    .focused($heroActionsFocused)
                    Spacer()
                }
                .padding(.top, 8)
            }
            .padding(.horizontal, 60)
            .padding(.bottom, 44)
            .id(meta.id)
            .transition(.opacity)
        }
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.8), value: meta.id)
        .focusSection()
    }

    /// First-run welcome: Wamda ships empty (Origin-style), so the
    /// one thing a new user must do is add an add-on. Big glass card,
    /// numbered steps, and a button that jumps straight to
    /// Settings -> Add-ons with the manifest field ready.
    private var onboardingCard: some View {
        VStack(spacing: 36) {
            ZStack {
                Circle()
                    .fill(store.palette.accent.opacity(0.18))
                    .frame(width: 170, height: 170)
                Image(systemName: "film")
                    .font(.system(size: 84, weight: .semibold))
                    .foregroundColor(store.palette.accent)
            }
            VStack(spacing: 14) {
                Text(store.tr("أهلًا بك في Wamda",
                              "Welcome to Wamda"))
                    .font(.system(size: 60, weight: .bold,
                                  design: store.settings
                                      .fontChoice.design))
                    .foregroundColor(store.palette.primaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(store.tr(
                    "Wamda يجي فارغ بدون أي محتوى أو مصادر — مثل Stremio Origin. المحتوى يجي من إضافاتك أنت، وبمجرد ما تضيف إضافة بتظهر كتالوجاتها وأفلامها ومسلسلاتها هنا.",
                    "Wamda ships empty with no content or sources — like Stremio Origin. Content comes from your own add-ons; once you add one, its catalogs, movies and shows appear here."))
                    .font(.system(size: 30))
                    .foregroundColor(store.palette.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 1250)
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
                    .font(.system(size: 34, weight: .bold))
                    .lineLimit(1)
                    .padding(.horizontal, 48)
                    .padding(.vertical, 22)
            }
            .buttonStyle(.borderedProminent)
            .tint(store.palette.accent)
            Text("https://…/manifest.json")
                .font(.system(size: 24, design: .monospaced))
                .foregroundColor(store.palette.secondaryText)
                .lineLimit(1)
        }
        .padding(64)
        .background(
            RoundedRectangle(cornerRadius: 36, style: .continuous)
                .fill(.ultraThinMaterial.opacity(0.65))
                .overlay(
                    RoundedRectangle(cornerRadius: 36,
                                     style: .continuous)
                        .stroke(store.palette.accent.opacity(0.35),
                                lineWidth: 2)))
        .shadow(color: store.palette.accent.opacity(0.25),
                radius: 40, y: 16)
        .padding(.horizontal, 120)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
    }

    private func onboardingStep(_ number: Int,
                                _ text: String) -> some View {
        HStack(spacing: 20) {
            Text("\(number)")
                .font(.system(size: 28, weight: .bold))
                .foregroundColor(.black)
                .frame(width: 52, height: 52)
                .background(Circle().fill(store.palette.accent))
            Text(text)
                .font(.system(size: 30))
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

    /// Catalog rows from add-ons. Publishes each row as it arrives
    /// (no all-or-nothing freeze), keeps previously loaded items on
    /// error, and shares the loaded items with the screensaver.
    private func loadCatalogRows() async {
        // No in-flight guard: the .task(id:) caller cancels the
        // previous load when add-ons change, and the loop below
        // checks cancellation per row — a guard here would swallow
        // the reload for a newly added add-on.
        guard !store.enabledAddons.isEmpty else { return }
        isLoadingCatalogs = true
        defer {
            isLoadingCatalogs = false
            catalogsLoadedOnce = true
        }
        loadError = nil

        let client = AddonClient()
        for row in visibleRows where row.kind == .catalog {
            guard !Task.isCancelled else { return }
            guard let manifestURL = row.addonManifestURL,
                  let type = row.catalogType,
                  let catalogID = row.catalogID,
                  let addon = store.enabledAddons.first(
                    where: { $0.manifestURL == manifestURL }) else {
                continue
            }
            do {
                let items = try await client.catalog(
                    addon: addon, type: type, catalogID: catalogID)
                // Cap per-row items: huge catalogs cost memory and
                // focus time; Discover shows the full catalog.
                rowItems[row.id] = Array(items.prefix(60))
            } catch {
                // Keep whatever was already loaded for this row.
                if rowItems[row.id] == nil {
                    rowItems[row.id] = []
                }
                loadError = error.localizedDescription
            }
            publishCatalogItems()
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
