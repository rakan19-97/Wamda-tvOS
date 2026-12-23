import SwiftUI

// MARK: - Discover
//
// Perf (item 37 — lag/freeze/disappearing text): catalogs load
// concurrently and publish progressively; publishing is cheap
// (no per-arrival filtering pass over every section, kids filter
// only for kids profiles); the list is a LazyVStack with stable
// section IDs; items are de-duplicated and capped per row.
// Poster artwork is downsampled + cached (Artwork/Components),
// and PosterImage no longer uses a GeometryReader per tile.
//
// Layout (Rakan, photo round): NO filter row on Discover — it
// clipped its Arabic labels and sat under the clock. Instead a
// full-width rotating banner of series (like the Home hero)
// tops the page; catalog rows follow. Back/Menu returns Home
// (explicit onExitCommand below; focus used to get trapped in
// the filter pickers / RTL rows).

/// Every catalog from every enabled add-on, as rows.

/// Side-by-side poster columns for Search / My List.
/// posterGridColumns returns ONE fixed column, so those
/// grids stacked posters vertically; adaptive repeats the
/// same card width across the available width.
@MainActor
private func sideBySidePosterColumns(
    _ store: AppStore) -> [GridItem] {
    let width = WamdaMetrics.posterWidth(store.settings)
    return [GridItem(.adaptive(minimum: width, maximum: width),
                     spacing: WamdaMetrics.itemSpacing)]
}

struct DiscoverView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.wamdaLeadingChromeInset)
    private var leadingChromeInset

    private struct Section: Identifiable {
        var id: String          // manifestURL|type|catalogID
        var title: String
        var items: [MetaPreview]
    }

    @State private var sections: [Section] = []
    @State private var isLoading = false
    @State private var loadTask: Task<Void, Never>?
    /// Monotonic load generation: a superseded load (add-on/
    /// profile/language change, retry) must never publish
    /// over the newer one.
    @State private var loadGeneration = 0
    /// Cached banner candidates: computing them scanned every
    /// section/item, and body asked for the hero several
    /// times per pass — a focus move paid for all of it.
    @State private var cachedBannerCandidates: [MetaPreview] = []
    // Rotating series banner (5-10 titles, pauses while focused;
    // left/right switches manually and resets the timer).
    @State private var bannerIndex = 0
    @State private var bannerManualToken = 0
    @FocusState private var bannerFocused: Bool
    /// First poster of the first row: banner move-down target.
    @FocusState private var firstRowFocused: Bool
    // Muted trailer preview when banner focus rests (direct only).
    @State private var bannerTrailer: AddonStream?
    @State private var bannerPreviewTask: Task<Void, Never>?
    /// Last focused poster (type-scoped) + its row, restored
    /// on return from detail.
    @State private var lastFocusedItemID: String?
    @State private var lastFocusedRowID: String?
    /// Default focus is claimed once, when the banner (or, with
    /// no banner, the first row) first exists; restoration after
    /// a detail page must never be overridden by it.
    @State private var didClaimDefaultFocus = false
    @FocusState private var retryFocused: Bool

    var body: some View {
        Group {
            if isLoading && !sections.isEmpty {
                HStack(spacing: 18) {
                    ProgressView()
                    Text(store.tr("جارٍ البحث في إضافاتك…",
                                  "Searching your add-ons…"))
                        .font(WamdaTypography.font(
                            store.settings, size: WamdaMetrics.bodySize,
                            weight: .semibold))
                        .foregroundColor(
                            store.palette.secondaryText)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, WamdaMetrics.sideMargin)
                .padding(.top, WamdaMetrics.verticalMargin)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: .topLeading)
                .allowsHitTesting(false)
                .accessibilityElement(children: .combine)
            }

            if store.enabledAddons.isEmpty {
                EmptyStateView(
                    symbol: "safari",
                    title: store.tr("لا توجد إضافات بعد", "No add-ons yet"),
                    message: store.tr(
                        "استورد إضافاتك من الإعدادات عشان تظهر كتالوجاتها هنا للاكتشاف.",
                        "Import your add-ons in Settings and their catalogs will show up here."),
                    actionTitle: store.tr("قسم الإضافات",
                                          "Add-ons"),
                    action: {
                        store.requestedSettingsSection = "addons"
                        store.requestedAppSection = "settings"
                    })
            } else if isLoading && sections.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: WamdaMetrics.rowSpacing) {
                        if let hero = bannerHero {
                            discoverBanner(hero)
                        }
                        if sections.isEmpty && !isLoading {
                            VStack(alignment: .leading, spacing: 32) {
                                Text(store.tr(
                                    "ما وصل محتوى من إضافاتك بعد. تأكد أن الإضافة مفعّلة، أو جرّب تحديثها من قسم الإضافات.",
                                    "No content arrived from your add-ons yet. Check the add-on is enabled, or refresh it in the Add-ons section."))
                                    .font(WamdaTypography.font(
                                        store.settings, size: WamdaMetrics.bodySize))
                                    .foregroundColor(
                                        store.palette.secondaryText)
                                    .lineLimit(4)
                                Button {
                                    loadTask?.cancel()
                                    loadTask = Task {
                                        await load(force: true)
                                    }
                                } label: {
                                    Label(store.tr(
                                        "إعادة المحاولة", "Retry"),
                                        systemImage: "arrow.clockwise")
                                        .font(WamdaTypography.font(
                                            store.settings, size: 28,
                                            weight: .bold))
                                        .foregroundColor(
                                            store.palette.primaryText)
                                        .lineLimit(1)
                                        .padding(.horizontal, 36)
                                        .frame(minHeight:
                                            WamdaMetrics.chipMinHeight)
                                        .background(
                                            store.palette.surface)
                                        .cornerRadius(16)
                                }
                                .buttonStyle(WamdaFocusButtonStyle(
                                    cornerRadius: 16, scale: 1.06))
                                .focused($retryFocused)
                            }
                            .padding(.leading, WamdaMetrics.sideMargin
                                     + leadingChromeInset)
                            .padding(.trailing, WamdaMetrics.sideMargin)
                            .padding(.top, 140)
                            .focusSection()
                        }
                        ForEach(sections) { section in
                            PosterRow(
                                title: section.title,
                                items: section.items,
                                onFocusItem: { item in
                                    if let item {
                                        lastFocusedItemID =
                                            item.typeScopedID
                                        lastFocusedRowID =
                                            section.id
                                    }
                                },
                                firstItemFocus: section.id
                                    == sections.first?.id
                                    ? $firstRowFocused : nil,
                                restoreFocusID: lastFocusedItemID,
                                rowID: section.id,
                                restoreRowID: lastFocusedRowID)
                        }
                        if isLoading {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        }
                    }
                    // No banner: 170 clears the overlay chrome;
                    // with a banner the art is full-bleed and
                    // rows start below it. Bottom is the shared
                    // 60pt margin so the last row can scroll
                    // clear of the screen edge under focus.
                    .padding(.top, bannerHero == nil ? 170 : 0)
                    .padding(.bottom, WamdaMetrics.verticalMargin)
                }
                // Banner artwork edge-to-edge under the chrome.
                .ignoresSafeArea()
                .focusSection()
            }
        }
        .task(id: loadSignature) {
            await load()
        }
        // Banner rotation: every ~6s, paused while the banner
        // holds focus (title never changes under the cursor)
        // and while the user is down in the rows (rotating an
        // off-screen banner re-rendered the page + fetched
        // artwork behind the posters being browsed).
        .task(id: "\(bannerFocused)|\(bannerManualToken)"
              + "|\(lastFocusedItemID == nil)") {
            guard !bannerFocused,
                  lastFocusedItemID == nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard !Task.isCancelled, bannerCandidates.count > 1
                else { continue }
                withAnimation(.easeInOut(duration: 0.8)) {
                    bannerIndex += 1
                }
            }
        }
        // Back/Menu: return Home. Explicit here because focus in
        // the old filter pickers / horizontal rows swallowed the
        // exit command and trapped the user on Discover. (Pushed
        // detail pages have their own handler; this view is not
        // on screen then.)
        .onExitCommand {
            store.requestedAppSection = "home"
        }
        .onChange(of: bannerHero?.typeScopedID) { _, heroID in
            claimDefaultFocusIfNeeded(heroID: heroID)
        }
        .onChange(of: isLoading) { _, loading in
            if !loading {
                claimDefaultFocusIfNeeded(
                    heroID: bannerHero?.typeScopedID)
            }
        }
        .onChange(of: sections.count) { _, count in
            // Content vanished under a claimed focus (add-ons
            // disabled/removed): allow a fresh claim so Retry
            // (or the empty state) can take focus instead of
            // leaving it dropped.
            if count == 0, !isLoading {
                didClaimDefaultFocus = false
                claimDefaultFocusIfNeeded(heroID: nil)
            }
        }
        .onChange(of: store.activeProfileID) { _, _ in
            // Stale profile rows: never show the previous
            // profile's sections/banner/restore target while
            // the new profile's catalogs load.
            sections = []
            cachedBannerCandidates = []
            bannerIndex = 0
            lastFocusedItemID = nil
            lastFocusedRowID = nil
            didClaimDefaultFocus = false
            stopBannerPreview()
        }
        .onChange(of: bannerFocused) { _, focused in
            if focused, let hero = bannerHero {
                // Back on the banner: row restore is done and
                // rotation may resume once focus leaves again.
                lastFocusedItemID = nil
                lastFocusedRowID = nil
                scheduleBannerPreview(for: hero)
            } else {
                stopBannerPreview()
            }
        }
        .onDisappear {
            loadTask?.cancel()
            stopBannerPreview()
        }
    }

    // MARK: Rotating series banner

    /// Reload when add-ons, their catalogs, profile, kids
    /// state, or language change. The old signature watched
    /// only manifest URL + enabled, so a manifest refresh
    /// that changed catalogs, a profile switch, or a language
    /// switch left stale rows on screen.
    private var loadSignature: String {
        var hasher = Hasher()
        for addon in store.addons {
            hasher.combine(addon.manifestURL)
            hasher.combine(addon.isEnabled)
            hasher.combine(addon.manifest.id)
            for catalog in addon.manifest.catalogs ?? [] {
                hasher.combine(catalog.type)
                hasher.combine(catalog.id)
                hasher.combine(catalog.name ?? "")
                hasher.combine(catalog.extra?.contains {
                    $0.isRequired == true
                } ?? false)
            }
        }
        hasher.combine(store.activeProfileID)
        hasher.combine(store.activeProfile.isKidsProfile)
        hasher.combine(store.settings.kidsMaxCertification.rawValue)
        hasher.combine(store.settings.language.rawValue)
        return String(hasher.finalize())
    }

    private var bannerCandidates: [MetaPreview] {
        cachedBannerCandidates
    }

    /// 5-10 series with backdrops from the loaded catalogs
    /// (any title as fallback while series are still loading).
    /// Rebuilt once per publish, not per body pass.
    private func refreshBannerCandidates() {
        var seen = Set<String>()
        var series: [MetaPreview] = []
        var rest: [MetaPreview] = []
        for section in sections {
            for item in section.items
            where !item.isAnimeLike
                && seen.insert(item.typeScopedID).inserted {
                let type = item.type.lowercased()
                if ["series", "tv", "show"].contains(type),
                   item.background != nil {
                    series.append(item)
                } else if item.background != nil {
                    rest.append(item)
                }
            }
        }
        let fresh = Array((series + rest).prefix(10))
        // Keep the same title showing across a progressive
        // publish when it is still a candidate: swapping the
        // banner identity under the cursor dropped focus.
        let currentID = bannerHero?.typeScopedID
        cachedBannerCandidates = fresh
        if let currentID,
           let index = fresh.firstIndex(where: {
               $0.typeScopedID == currentID
           }) {
            bannerIndex = index
        } else if bannerIndex >= fresh.count {
            bannerIndex = 0
        }
    }

    private var bannerHero: MetaPreview? {
        let candidates = bannerCandidates
        guard !candidates.isEmpty else { return nil }
        return candidates[bannerIndex % candidates.count]
    }

    /// Full-screen banner like the Home hero: edge-to-edge under
    /// the chrome, full height (1080pt), title/meta/synopsis
    /// overlaid, rows below on scroll. The whole banner is one
    /// focusable link: Select opens the title, left/right
    /// switches banner title manually (rotation pauses while
    /// focused, timer resets on a manual move), up = chrome,
    /// down = first row.
    private func discoverBanner(_ meta: MetaPreview) -> some View {
        NavigationLink(value: meta) {
            ZStack(alignment: .bottomLeading) {
                PosterImage(urlString: meta.background ?? meta.poster,
                            title: meta.name, kind: .backdrop,
                            fallbackURLString: meta.poster,
                            qualityOverride: .uhd4k,
                            maxPixelSize: 2560)
                    .frame(maxWidth: .infinity)
                    .frame(height: 1080)
                    .id(meta.typeScopedID)
                    .transition(.opacity)
                if bannerFocused,
                   let trailer = bannerTrailer,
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
                    Text(store.tr("مسلسلات مميزة", "Featured Series"))
                        .font(WamdaTypography.font(
                            store.settings, size: WamdaMetrics.bodySize, weight: .bold))
                        .foregroundColor(Color.white.opacity(0.85))
                        .lineLimit(1)
                    Text(meta.name)
                        .font(WamdaTypography.displayFont(
                            store.settings, size: 68, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 1300, alignment: .leading)
                    HStack(spacing: 14) {
                        Text(meta.type == "series"
                             ? store.tr("مسلسل", "Series")
                             : store.tr("فيلم", "Movie"))
                        if let year = meta.displayYear {
                            Text("• " + year)
                        }
                        if let rating = meta.imdbRating {
                            IMDbStarRating(
                                text: String(format: "%.1f",
                                             rating.value),
                                size: 28)
                        }
                    }
                    .font(WamdaTypography.font(
                        store.settings, size: 28, weight: .semibold))
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(1)
                    if let description = meta.description,
                       !description.isEmpty {
                        Text(description)
                            .font(WamdaTypography.font(
                                store.settings, size: 27))
                            .lineLimit(3)
                            .foregroundColor(
                                Color.white.opacity(0.85))
                            .fixedSize(horizontal: false,
                                       vertical: true)
                            .frame(maxWidth: 1150,
                                   alignment: .leading)
                    }
                    HStack(spacing: 28) {
                        Label(store.tr("اضغط للتفاصيل والتشغيل",
                                       "Select for Details & Play"),
                              systemImage: "play.fill")
                            .font(WamdaTypography.font(
                                store.settings, size: 27,
                                weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 32)
                            .frame(minHeight: WamdaMetrics.chipMinHeight)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(.ultraThinMaterial
                                        .opacity(0.8)))
                            .overlay(
                                Capsule(style: .continuous)
                                    .stroke(Color.white.opacity(0.35),
                                            lineWidth: 1.5))
                        Spacer(minLength: 0)
                        if bannerCandidates.count > 1 {
                            HStack(spacing: 10) {
                                Image(systemName:
                                    "chevron.left.chevron.right")
                                    .font(.system(size: 23,
                                                  weight: .semibold))
                                ForEach(bannerCandidates.indices,
                                        id: \.self) { index in
                                    Circle()
                                        .fill(index == bannerIndex
                                                % max(bannerCandidates
                                                    .count, 1)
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
                }
                .padding(.leading, WamdaMetrics.sideMargin
                         + leadingChromeInset)
                .padding(.trailing, WamdaMetrics.sideMargin)
                .padding(.bottom, WamdaMetrics.verticalMargin)
                .id(meta.typeScopedID)
                .transition(.opacity)
            }
            .frame(maxWidth: .infinity)
            .animation(.easeInOut(duration: 0.8),
                       value: meta.typeScopedID)
        }
        .buttonStyle(WamdaFocusButtonStyle(cornerRadius: 0,
                                           scale: 1.0,
                                           ringInset: 8))
        .focused($bannerFocused)
        .focusSection()
        .onMoveCommand { direction in
            handleBannerMove(direction)
        }
    }

    /// Remote control of the banner while it holds focus:
    /// left/right = previous/next title (mirrored in RTL),
    /// up = chrome, down = first poster row.
    private func handleBannerMove(
        _ direction: MoveCommandDirection) {
        switch direction {
        case .left, .right:
            let candidates = bannerCandidates
            guard candidates.count > 1 else { return }
            let isRTL = store.settings.language.layoutDirection
                == .rightToLeft
            let forward = (direction == .left) == isRTL
            let current = bannerIndex % candidates.count
            let next = (current
                + (forward ? 1 : candidates.count - 1))
                % candidates.count
            stopBannerPreview()
            withAnimation(.easeInOut(duration: 0.5)) {
                bannerIndex = next
            }
            bannerManualToken += 1
            scheduleBannerPreview(for: candidates[next])
        case .up:
            // Resign first: two live FocusStates fought and
            // focus snapped back to the banner.
            bannerFocused = false
            NotificationCenter.default.post(
                name: .wamdaFocusChrome, object: nil)
        case .down:
            bannerFocused = false
            if sections.isEmpty {
                retryFocused = true
            } else {
                firstRowFocused = true
            }
        @unknown default:
            break
        }
    }

    /// First entry lands on the banner (Discover's default
    /// focus); with no banner it lands on the first poster, or
    /// Retry when nothing loaded. Claimed once only, and never
    /// when a poster is waiting to be restored, so returning
    /// from a detail page keeps the user's place. Deferred a
    /// runloop turn so the target exists in the focus engine.
    private func claimDefaultFocusIfNeeded(heroID: String?) {
        guard !didClaimDefaultFocus, lastFocusedItemID == nil
        else { return }
        if heroID != nil {
            didClaimDefaultFocus = true
            Task { @MainActor in bannerFocused = true }
        } else if !isLoading, !sections.isEmpty {
            didClaimDefaultFocus = true
            Task { @MainActor in firstRowFocused = true }
        } else if !isLoading, sections.isEmpty,
                  !store.enabledAddons.isEmpty {
            didClaimDefaultFocus = true
            Task { @MainActor in retryFocused = true }
        }
    }

    /// Banner-focus preview: same delay/direct-only rules as Home.
    private func scheduleBannerPreview(for item: MetaPreview) {
        bannerPreviewTask?.cancel()
        guard let delay = store.settings.trailerPreviewDelay.seconds
        else {
            bannerTrailer = nil
            return
        }
        bannerTrailer = nil
        bannerPreviewTask = Task { @MainActor in
            async let fetchedTrailer = DiscoveryService.directTrailer(
                for: item, store: store)
            try? await Task.sleep(
                nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, bannerFocused,
                  bannerHero?.typeScopedID
                    == item.typeScopedID,
                  let trailer = await fetchedTrailer else { return }
            guard !Task.isCancelled, bannerFocused else { return }
            withAnimation { bannerTrailer = trailer }
        }
    }

    private func stopBannerPreview() {
        bannerPreviewTask?.cancel()
        bannerPreviewTask = nil
        if bannerTrailer != nil {
            withAnimation { bannerTrailer = nil }
        }
    }

    // MARK: Loading (concurrent, progressive, cancellable)

    private struct CatalogJob {
        var order: Int
        var sectionID: String
        var title: String
        var addon: InstalledAddon
        var type: String
        var catalogID: String
        var extra: [String: String]
    }

    private func load(force: Bool = false) async {
        // No isLoading guard: a signature change cancels the
        // old .task and starts this one while isLoading is
        // still true — guarding on it swallowed the reload
        // and left the previous profile/add-ons on screen.
        // The generation token arbitrates publishing instead.
        _ = force
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        defer {
            if generation == loadGeneration {
                isLoading = false
            }
        }

        var jobs: [CatalogJob] = []
        var seenSectionIDs = Set<String>()
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? [] {
                let requiresExtra = catalog.extra?.contains {
                    $0.isRequired == true
                } ?? false
                if requiresExtra { continue }
                let sectionID = "\(addon.manifestURL)"
                    + "|\(catalog.type)|\(catalog.id)"
                // A manifest listing one catalog twice made
                // duplicate section IDs (rows vanished).
                guard seenSectionIDs.insert(sectionID).inserted
                else { continue }
                jobs.append(CatalogJob(
                    order: jobs.count,
                    sectionID: sectionID,
                    title: catalog.name ?? addon.manifest.name,
                    addon: addon, type: catalog.type,
                    catalogID: catalog.id, extra: [:]))
            }
        }
        if jobs.isEmpty {
            sections = []
            cachedBannerCandidates = []
            return
        }

        // Fetch up to 4 catalogs at a time; publish each section as
        // it lands (kept in manifest order) so the screen fills in
        // instead of freezing until the slowest add-on answers.
        var loadedByOrder: [Int: Section] = [:]
        let client = store.addonClient
        await withTaskGroup(of: (Int, Section?).self) { group in
            var iterator = jobs.makeIterator()
            func enqueueNext() {
                guard let job = iterator.next() else { return }
                group.addTask {
                    let items = try? await client.catalog(
                        addon: job.addon, type: job.type,
                        catalogID: job.catalogID, extra: job.extra)
                    guard let items, !items.isEmpty else {
                        return (job.order, nil)
                    }
                    return (job.order, Section(
                        id: job.sectionID, title: job.title,
                        items: items
                            .deduplicatedByTypeScopedID(
                                limit: 40)))
                }
            }
            for _ in 0..<min(8, jobs.count) { enqueueNext() }
            for await (order, section) in group {
                if Task.isCancelled
                    || generation != loadGeneration {
                    group.cancelAll()
                    break
                }
                if let section {
                    loadedByOrder[order] = section
                    publish(loadedByOrder,
                            generation: generation)
                }
                enqueueNext()
            }
        }
        guard !Task.isCancelled,
              generation == loadGeneration else { return }
        publish(loadedByOrder, generation: generation)
        // Share loaded catalog posters with the screensaver.
        store.publishHomeCatalogItems(
            sections.flatMap { $0.items })
    }

    private func publish(_ loadedByOrder: [Int: Section],
                         generation: Int) {
        guard generation == loadGeneration else { return }
        // Cheap publish: kids filtering only for kids profiles,
        // no filtering/sorting pass over every section per arrival
        // (that, plus a GeometryReader per poster, was the freeze).
        let isKids = store.activeProfile.isKidsProfile
        sections = loadedByOrder.keys.sorted().compactMap { order in
            guard let section = loadedByOrder[order] else { return nil }
            let items = isKids
                ? store.kidsFiltered(section.items) : section.items
            return items.isEmpty
                ? nil
                : Section(id: section.id, title: section.title,
                          items: items)
        }
        refreshBannerCandidates()
    }
}

// MARK: - Library

struct LibraryView: View {
    @EnvironmentObject private var store: AppStore
    /// Default focus: first poster of the first non-empty row.
    @FocusState private var firstItemFocused: Bool
    /// Last focused poster (type-scoped) + row, restored on
    /// return from detail.
    @State private var lastFocusedItemID: String?
    @State private var lastFocusedRowID: String?
    /// Cached rows: mapping/filtering My List + every
    /// collection on each body pass made focus moves pay
    /// for the whole library.
    @State private var cachedItems: [MetaPreview] = []
    @State private var cachedCollections: [CollectionRow] = []

    private struct CollectionRow: Identifiable {
        var id: String
        var name: String
        var items: [MetaPreview]
    }

    private func refreshLibrary() {
        cachedItems = store.kidsFiltered(store.myListItems.map {
            MetaPreview(id: $0.metaID, type: $0.type,
                        name: $0.name, poster: $0.poster,
                        background: $0.background)
        }).deduplicatedByTypeScopedID(limit: 200)
        // Empty collections (and duplicate collection ids)
        // rendered title-only rows with nothing focusable;
        // a library of only empty collections stranded focus.
        var seen = Set<String>()
        cachedCollections = store.activeProfile.collections
            .compactMap { collection -> CollectionRow? in
                guard seen.insert(collection.id).inserted
                else { return nil }
                let items = store.kidsFiltered(
                    collection.items.map {
                        MetaPreview(id: $0.metaID, type: $0.type,
                                    name: $0.name,
                                    poster: $0.poster,
                                    background: $0.background)
                    }).deduplicatedByTypeScopedID(limit: 200)
                return items.isEmpty ? nil : CollectionRow(
                    id: collection.id, name: collection.name,
                    items: items)
            }
    }

    var body: some View {
        Group {
            if cachedItems.isEmpty
                && cachedCollections.isEmpty {
                EmptyStateView(
                    symbol: "books.vertical",
                    title: store.tr("مكتبتك فارغة", "Your library is empty"),
                    message: store.tr(
                        "أضف أفلامًا ومسلسلات لقائمتك من صفحة التفاصيل، وبتظهر هنا مع مجموعاتك الخاصة.",
                        "Add movies and shows from their detail pages; they'll appear here with your collections."),
                    actionTitle: store.tr("الرئيسية", "Home"),
                    action: {
                        store.requestedAppSection = "home"
                    })
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading,
                               spacing: WamdaMetrics.rowSpacing) {
                        if !cachedItems.isEmpty {
                            PosterRow(
                                title: store.tr("قائمتي", "My List"),
                                items: cachedItems,
                                onFocusItem: { item in
                                    if let item {
                                        lastFocusedItemID =
                                            item.typeScopedID
                                        lastFocusedRowID =
                                            "library.mylist"
                                    }
                                },
                                firstItemFocus:
                                    $firstItemFocused,
                                restoreFocusID:
                                    lastFocusedItemID,
                                rowID: "library.mylist",
                                restoreRowID:
                                    lastFocusedRowID)
                        }
                        ForEach(cachedCollections) { collection in
                            PosterRow(
                                title: collection.name,
                                items: collection.items,
                                onFocusItem: { item in
                                    if let item {
                                        lastFocusedItemID =
                                            item.typeScopedID
                                        lastFocusedRowID =
                                            collection.id
                                    }
                                },
                                firstItemFocus: cachedItems.isEmpty
                                    && collection.id
                                        == cachedCollections
                                            .first?.id
                                    ? $firstItemFocused : nil,
                                restoreFocusID:
                                    lastFocusedItemID,
                                rowID: collection.id,
                                restoreRowID:
                                    lastFocusedRowID)
                        }
                    }
                    .padding(.top, WamdaMetrics.verticalMargin)
                    .padding(.bottom, WamdaMetrics.verticalMargin)
                }
                .focusSection()
            }
        }
        .onAppear {
            refreshLibrary()
            // First entry: first poster. Restoration is
            // handled by PosterRow (restoreFocusID); only
            // claim the default when nothing is restored.
            if lastFocusedItemID == nil,
               !cachedItems.isEmpty
                || !cachedCollections.isEmpty {
                Task { @MainActor in
                    firstItemFocused = true
                }
            }
        }
        .onChange(of: store.activeProfileID) { _, _ in
            // Stale profile rows/restore target.
            lastFocusedItemID = nil
            lastFocusedRowID = nil
            refreshLibrary()
        }
        .onChange(of: store.activeProfile.isKidsProfile) {
            _, _ in refreshLibrary()
        }
        .onChange(of: store.activeProfile.library.count) {
            _, _ in refreshLibrary()
        }
        .onChange(of: store.activeProfile.watchlist.count) {
            _, _ in refreshLibrary()
        }
        .onChange(of: store.activeProfile.collections.count) {
            _, _ in refreshLibrary()
        }
    }
}

// MARK: - Search

/// Searches across add-on catalogs that declare the `search` extra.
///
/// Compact in-app keyboard (Rakan 2026-12-22): the system tvOS
/// keyboard is full-screen and hides the results, so search no
/// longer uses a TextField at all. A frosted-glass keyboard
/// panel (~40% of the width, leading side) sits beside the live
/// results; every key press updates `query`, and the existing
/// 300ms-debounced live search republishes results per letter
/// while focus stays on the keyboard. Focus crosses between the
/// panel and the results geometrically (two focusSections), and
/// the explicit "to results" / "back to keyboard" buttons are a
/// guaranteed bridge if geometry ever fails. Focus here is
/// white-on-black glass only — never the amber accent ring the
/// shared focus styles draw. Trade-off: no system dictation
/// microphone (that only exists inside the full-screen system
/// keyboard this replaces).
struct SearchView: View {
    @EnvironmentObject private var store: AppStore
    @State private var query = ""
    @State private var results: [MetaPreview] = []
    @State private var isSearching = false
    @State private var searchedOnce = false
    @State private var searchTask: Task<Void, Never>?
    /// Monotonic search generation: stale parallel responses
    /// from an older query never overwrite newer results.
    @State private var searchGeneration = 0
    /// Focused keyboard key (letter or utility id), restored
    /// when crossing back from the results.
    @FocusState private var focusedKeyID: String?
    @State private var lastFocusedKeyID: String?
    /// Focused result, restored on return from a detail page
    /// (the keyboard only claims focus on first entry).
    @FocusState private var focusedResultID: String?
    @State private var lastFocusedResultID: String?
    /// Keyboard script, independent of the UI language; nil
    /// follows the UI language until the user toggles it.
    @State private var keyboardArabicOverride: Bool?
    @State private var showingNumbers = false
    /// Result filters: type (all/movies/series) + genre.
    /// Client-side over the live results, so they apply
    /// instantly per letter and work whatever extras each
    /// add-on's search catalog declares.
    @State private var typeFilter: String? = nil
    @State private var genreFilter: String? = nil
    /// Cached filtered results + genre chips. Body used to
    /// recompute both several times per pass (results column,
    /// count, chips, two onChange observers), each genre
    /// rebuilding the alias dictionary — typing/focus lag.
    @State private var cachedFiltered: [MetaPreview] = []
    @State private var cachedGenres: [GenreOption] = []
    /// Focus ownership for the chips + keyboard bridge, which
    /// previously had no FocusState: focus sat there while
    /// both tracked states read nil.
    @FocusState private var focusedChipID: String?
    @FocusState private var keyboardButtonFocused: Bool

    private var keyboardIsArabic: Bool {
        keyboardArabicOverride
            ?? (store.settings.language == .arabic)
    }

    /// Canonical genre key: Arabic and English spellings of
    /// one genre (from different add-ons) filter together.
    private static func canonicalGenre(_ genre: String) -> String {
        let value = genre.trimmingCharacters(
            in: .whitespaces).lowercased()
        return genreAliases[value] ?? value
    }

    private static let genreAliases: [String: String] = [
            "action": "action", "أكشن": "action", "اكشن": "action",
            "adventure": "adventure", "مغامرة": "adventure",
            "مغامرات": "adventure",
            "animation": "animation", "رسوم متحركة": "animation",
            "أنمي": "animation", "انمي": "animation",
            "comedy": "comedy", "كوميديا": "comedy",
            "كوميدي": "comedy",
            "crime": "crime", "جريمة": "crime",
            "documentary": "documentary", "وثائقي": "documentary",
            "drama": "drama", "دراما": "drama",
            "family": "family", "عائلي": "family",
            "fantasy": "fantasy", "خيال": "fantasy",
            "فانتازيا": "fantasy",
            "history": "history", "تاريخي": "history",
            "horror": "horror", "رعب": "horror",
            "music": "music", "موسيقى": "music",
            "mystery": "mystery", "غموض": "mystery",
            "romance": "romance", "رومانسي": "romance",
            "رومانسية": "romance",
            "science fiction": "scifi", "sci-fi": "scifi",
            "خيال علمي": "scifi",
            "thriller": "thriller", "إثارة": "thriller",
            "اثارة": "thriller", "تشويق": "thriller",
            "war": "war", "حرب": "war",
            "western": "western", "غربي": "western",
    ]

    private func genreLabel(_ canonical: String,
                            sample: String) -> String {
        let arabic = store.settings.language == .arabic
        if let pair = Self.genreLabels[canonical] {
            return arabic ? pair.0 : pair.1
        }
        return sample
    }

    private static let genreLabels: [String: (String, String)] = [
            "action": ("أكشن", "Action"),
            "adventure": ("مغامرات", "Adventure"),
            "animation": ("رسوم متحركة", "Animation"),
            "comedy": ("كوميديا", "Comedy"),
            "crime": ("جريمة", "Crime"),
            "documentary": ("وثائقي", "Documentary"),
            "drama": ("دراما", "Drama"),
            "family": ("عائلي", "Family"),
            "fantasy": ("فانتازيا", "Fantasy"),
            "history": ("تاريخي", "History"),
            "horror": ("رعب", "Horror"),
            "music": ("موسيقى", "Music"),
            "mystery": ("غموض", "Mystery"),
            "romance": ("رومانسي", "Romance"),
            "scifi": ("خيال علمي", "Sci-Fi"),
            "thriller": ("إثارة", "Thriller"),
            "war": ("حرب", "War"),
            "western": ("غربي", "Western"),
    ]

    /// Results after type + genre filters (cached in
    /// cachedFiltered; recomputed only when inputs change).
    private func computeFilteredResults() -> [MetaPreview] {
        results.filter { item in
            if let typeFilter,
               !AddonResource.typesMatch(item.type, typeFilter) {
                return false
            }
            if let genreFilter {
                let genres = (item.genres ?? []).map {
                    Self.canonicalGenre($0)
                }
                if !genres.contains(genreFilter) { return false }
            }
            return true
        }
    }

    private struct GenreOption: Identifiable {
        var key: String
        var label: String
        var id: String { key }
    }

    /// Genres actually present in the type-filtered results,
    /// most frequent first (canonical key + a sample label).
    private func computeAvailableGenres() -> [GenreOption] {
        var counts: [String: Int] = [:]
        var samples: [String: String] = [:]
        for item in results {
            if let typeFilter,
               !AddonResource.typesMatch(item.type, typeFilter) {
                continue
            }
            for genre in item.genres ?? [] {
                let key = Self.canonicalGenre(genre)
                guard !key.isEmpty else { continue }
                counts[key, default: 0] += 1
                if samples[key] == nil { samples[key] = genre }
            }
        }
        return counts.keys
            .sorted {
                counts[$0, default: 0] != counts[$1, default: 0]
                    ? counts[$0, default: 0]
                        > counts[$1, default: 0]
                    : $0 < $1
            }
            .prefix(18)
            .map { GenreOption(
                key: $0,
                label: genreLabel(
                    $0, sample: samples[$0] ?? $0)) }
    }

    /// Recompute cached filtered/genres once per input
    /// change, drop a genre filter that no longer exists,
    /// and keep focus inside the grid if its poster vanished.
    private func refreshSearchCaches() {
        cachedGenres = computeAvailableGenres()
        if let genreFilter,
           !cachedGenres.contains(where: {
               $0.key == genreFilter
           }) {
            self.genreFilter = nil
        }
        cachedFiltered = computeFilteredResults()
        validateFocusedResult()
    }

    private func validateFocusedResult() {
        guard let staleID = focusedResultID,
              !cachedFiltered.contains(where: {
                  $0.typeScopedID == staleID
              }) else { return }
        // Only re-aim when focus actually was in the grid.
        // While the user types on the keyboard (or sits on a
        // chip), a republish must never yank focus into the
        // results; just forget the stale poster.
        guard focusedKeyID == nil, focusedChipID == nil,
              !keyboardButtonFocused else {
            focusedResultID = nil
            return
        }
        let firstID = cachedFiltered.first?.typeScopedID
        // Next runloop: re-aiming focus inside the update
        // that removed the poster fought the focus engine.
        DispatchQueue.main.async {
            guard focusedResultID == nil
                    || focusedResultID == staleID else {
                return
            }
            if let firstID {
                focusedResultID = firstID
            } else {
                focusedResultID = nil
                focusedKeyID = keyboardEntryKeyID
            }
        }
    }

    /// Add-on/search-catalog signature: results from a
    /// removed/disabled add-on must not stay on screen.
    private var searchAddonSignature: String {
        var hasher = Hasher()
        for addon in store.addons {
            hasher.combine(addon.manifestURL)
            hasher.combine(addon.isEnabled)
            hasher.combine(addon.manifest.id)
            for catalog in addon.manifest.catalogs ?? []
            where catalog.supportsSearch {
                hasher.combine(catalog.type)
                hasher.combine(catalog.id)
            }
        }
        hasher.combine(store.settings.language.rawValue)
        return String(hasher.finalize())
    }

    /// Key rows in VISUAL left-to-right order (the panel forces
    /// LTR geometry, so focus moves the way the keys look). The
    /// Arabic rows are the standard layout read right-to-left:
    /// ض is the rightmost key of the top row, ش of the home row.
    private var keyRows: [[String]] {
        if showingNumbers {
            return [
                ["1", "2", "3", "4", "5",
                 "6", "7", "8", "9", "0"],
                ["-", "/", ":", ";", "(",
                 ")", "&", "@", "\"", "'"],
                [".", ",", "?", "!", "_",
                 "+", "=", "*", "#", "%"],
            ]
        }
        if keyboardIsArabic {
            return [
                ["د", "ج", "ح", "خ", "ه", "ع",
                 "غ", "ف", "ق", "ث", "ص", "ض"],
                ["ط", "ك", "م", "ن", "ت", "ا",
                 "ل", "ب", "ي", "س", "ش"],
                // Hamza forms أ إ آ are real keys (they were
                // missing, so titles spelled with hamza could
                // not even be typed); لا is typed ل + ا.
                ["ذ", "ظ", "ز", "و", "ة", "ى",
                 "أ", "إ", "آ", "ر", "ؤ", "ء", "ئ"],
            ]
        }
        return [
            ["q", "w", "e", "r", "t",
             "y", "u", "i", "o", "p"],
            ["a", "s", "d", "f", "g",
             "h", "j", "k", "l"],
            ["z", "x", "c", "v", "b", "n", "m"],
        ]
    }

    /// Utility key ids: stable across layouts, so toggling the
    /// script/numbers never drops focus off the pressed key.
    private var utilityKeyIDs: [String] {
        ["key-lang", "key-numbers", "key-space",
         "key-delete", "key-clear", "key-results"]
    }

    private var currentKeyIDs: Set<String> {
        Set(keyRows.flatMap { $0 } + utilityKeyIDs)
    }

    /// Where focus lands entering the keyboard: the last key
    /// used if it still exists in this layout, else the first
    /// letter in reading order.
    private var keyboardEntryKeyID: String {
        if let lastFocusedKeyID,
           currentKeyIDs.contains(lastFocusedKeyID) {
            return lastFocusedKeyID
        }
        if showingNumbers { return "1" }
        return keyboardIsArabic ? "ض" : "q"
    }

    var body: some View {
        GeometryReader { geo in
            HStack(alignment: .top, spacing: 36) {
                keyboardPanel(
                    width: max(geo.size.width * 0.40, 540))
                resultsColumn
            }
            .padding(.horizontal, 60)
            .padding(.top, 24)
            .padding(.bottom, 48)
            .frame(width: geo.size.width,
                   height: geo.size.height)
        }
        // True black behind the glass, whatever the theme.
        .background(Color.black.ignoresSafeArea())
        .onChange(of: focusedKeyID) { _, newValue in
            if let newValue { lastFocusedKeyID = newValue }
        }
        .onChange(of: focusedResultID) { _, newValue in
            if let newValue { lastFocusedResultID = newValue }
        }
        .onChange(of: results) { _, _ in
            refreshSearchCaches()
        }
        .onChange(of: typeFilter) { _, _ in
            refreshSearchCaches()
        }
        .onChange(of: genreFilter) { _, _ in
            refreshSearchCaches()
        }
        .onChange(of: store.settings.language) { _, _ in
            refreshSearchCaches()
        }
        .onAppear {
            refreshSearchCaches()
            // Returning from a result's detail page restores
            // that poster; first entry focuses the keyboard.
            // Deferred: claiming focus synchronously in
            // onAppear fought the chrome's own claim before.
            Task { @MainActor in
                if let lastFocusedResultID,
                   cachedFiltered.contains(where: {
                       $0.typeScopedID == lastFocusedResultID
                   }) {
                    focusedResultID = lastFocusedResultID
                } else {
                    focusedKeyID = keyboardEntryKeyID
                }
            }
        }
        .onChange(of: searchAddonSignature) { _, _ in
            // Add-on removed/disabled or language changed:
            // stale results from it must not stay searchable.
            if query.trimmingCharacters(
                in: .whitespaces).isEmpty {
                results = []
                searchedOnce = false
            } else {
                runSearch()
            }
        }
        .onChange(of: store.activeProfileID) { _, _ in
            // Profile switch refilter: results fetched under
            // the previous profile must not stay on screen
            // in a kids profile.
            results = store.kidsFiltered(results)
            if let lastFocusedResultID,
               !results.contains(where: {
                   $0.typeScopedID == lastFocusedResultID
               }) {
                self.lastFocusedResultID = nil
            }
            if !query.trimmingCharacters(
                in: .whitespaces).isEmpty {
                runSearch()
            }
        }
        .onChange(of: store.activeProfile.isKidsProfile) { _, _ in
            results = store.kidsFiltered(results)
        }
        .onChange(of: query) { _, newValue in
            // Live results per typed letter (debounced 300ms so
            // add-ons are not hit on every keystroke; cancelling
            // the task + bumping the generation drops stale
            // in-flight responses). Previous results stay on
            // screen beside the keyboard while the new query
            // loads — blanking per letter felt like lag.
            searchTask?.cancel()
            let term = newValue.trimmingCharacters(
                in: .whitespaces)
            if term.isEmpty {
                // Invalidate any in-flight search too: its
                // late publish must not resurrect results
                // for a cleared query.
                searchGeneration += 1
                results = []
                searchedOnce = false
                isSearching = false
                return
            }
            searchGeneration += 1
            searchTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                await search(term: term)
            }
        }
    }

    // MARK: Keyboard panel

    private func keyboardPanel(width: CGFloat) -> some View {
        VStack(spacing: 16) {
            queryField
            // LTR geometry inside the panel: key order and
            // left/right focus movement match what is drawn,
            // in both UI languages.
            VStack(spacing: 12) {
                ForEach(keyRows.indices, id: \.self) { row in
                    HStack(spacing: 8) {
                        ForEach(keyRows[row], id: \.self) { key in
                            letterKey(key)
                        }
                    }
                    .frame(maxHeight: .infinity)
                }
                utilityRow
                    .frame(height: 80)
            }
            .environment(\.layoutDirection, .leftToRight)
            resultsButton
                .frame(height: 68)
            Text(store.tr(
                "النتائج تتحدث مع كل حرف. حرّك لليسار أو اضغط «إلى النتائج» للتنقل فيها.",
                "Results update with every letter. Move right or press To Results to browse them."))
                .font(WamdaTypography.font(
                    store.settings,
                    size: WamdaMetrics.captionSize))
                .foregroundColor(.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .frostedGlass(cornerRadius: 32)
        .focusSection()
    }

    /// Read-only query display (NOT a TextField: selecting one
    /// is what opened the full-screen system keyboard).
    private var queryField: some View {
        HStack(spacing: 18) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 30, weight: .semibold))
                .foregroundColor(.white.opacity(0.65))
            Text(query.isEmpty
                 ? store.tr("ابحث عن فيلم أو مسلسل…",
                            "Search movies & shows…")
                 : query)
                .font(WamdaTypography.font(store.settings,
                                           size: 32,
                                           weight: .semibold))
                .foregroundColor(query.isEmpty
                                 ? .white.opacity(0.45)
                                 : .white)
                .lineLimit(1)
                // Keep the end of a long query visible.
                .truncationMode(.head)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            if isSearching {
                ProgressView()
                    .tint(.white)
            }
        }
        .padding(.horizontal, 26)
        .frame(height: 88)
        .frostedGlass(cornerRadius: 20)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(query.isEmpty
            ? store.tr("حقل البحث فارغ", "Search field, empty")
            : query)
    }

    private func letterKey(_ key: String) -> some View {
        Button {
            appendToQuery(key)
        } label: {
            // Fixed glyph size: the 200% text-size setting
            // would overflow a 12-across Arabic row.
            Text(key)
                .font(.system(size: 30, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .buttonStyle(SearchGlassKeyStyle(cornerRadius: 16))
        .focused($focusedKeyID, equals: key)
        .accessibilityLabel(key)
    }

    private var utilityRow: some View {
        HStack(spacing: 8) {
            utilityKey(id: "key-lang",
                       title: keyboardIsArabic ? "EN" : "عربي",
                       label: store.tr("تبديل لغة لوحة المفاتيح",
                                       "Switch keyboard language")) {
                keyboardArabicOverride = !keyboardIsArabic
            }
            .frame(width: 104)
            utilityKey(id: "key-numbers",
                       title: showingNumbers
                           ? (keyboardIsArabic ? "أبجد" : "ABC")
                           : "123",
                       label: store.tr("الأرقام والرموز",
                                       "Numbers and symbols")) {
                showingNumbers.toggle()
            }
            .frame(width: 104)
            // Space takes the leftover width.
            utilityKey(id: "key-space",
                       title: store.tr("مسافة", "Space"),
                       label: store.tr("مسافة", "Space")) {
                appendSpace()
            }
            utilityKey(id: "key-delete",
                       symbol: "delete.left",
                       label: store.tr("حذف حرف",
                                       "Delete character")) {
                if !query.isEmpty { query.removeLast() }
            }
            .frame(width: 104)
            utilityKey(id: "key-clear",
                       symbol: "xmark.circle",
                       label: store.tr("مسح البحث",
                                       "Clear search")) {
                query = ""
            }
            .frame(width: 104)
        }
    }

    private func utilityKey(id: String,
                            title: String? = nil,
                            symbol: String? = nil,
                            label: String,
                            action: @escaping () -> Void)
        -> some View {
        Button(action: action) {
            Group {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 30,
                                      weight: .semibold))
                } else {
                    Text(title ?? "")
                        .font(.system(size: 26,
                                      weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
        }
        .buttonStyle(SearchGlassKeyStyle(cornerRadius: 16))
        .focused($focusedKeyID, equals: id)
        .accessibilityLabel(label)
    }

    /// Guaranteed keyboard -> results bridge (geometric focus
    /// movement across the two sections also works). Never
    /// disabled: a disabled button is unfocusable on tvOS and
    /// breaks the focus path.
    private var resultsButton: some View {
        Button {
            goToResults()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "rectangle.grid.2x2")
                    .font(.system(size: 26, weight: .semibold))
                Text(cachedFiltered.isEmpty
                     ? store.tr("إلى النتائج", "To Results")
                     : store.tr(
                        "إلى النتائج (\(cachedFiltered.count))",
                        "To Results (\(cachedFiltered.count))"))
                    .font(WamdaTypography.font(
                        store.settings, size: 28,
                        weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .buttonStyle(SearchGlassKeyStyle(cornerRadius: 20))
        .focused($focusedKeyID, equals: "key-results")
    }

    private func appendToQuery(_ key: String) {
        guard query.count < 80 else { return }
        query += key
    }

    private func appendSpace() {
        guard !query.isEmpty, !query.hasSuffix(" "),
              query.count < 80 else { return }
        query += " "
    }

    private func goToResults() {
        if let lastFocusedResultID,
           cachedFiltered.contains(where: {
               $0.typeScopedID == lastFocusedResultID
           }) {
            focusedResultID = lastFocusedResultID
        } else if let first = cachedFiltered.first {
            focusedResultID = first.typeScopedID
        } else {
            // Nothing to cross to yet: search right now
            // instead of waiting out the debounce.
            runSearch()
        }
    }

    // MARK: Results column

    private var resultsColumn: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 18) {
                Text(store.tr("النتائج", "Results"))
                    .font(WamdaTypography.font(
                        store.settings,
                        size: WamdaMetrics.rowTitleSize,
                        weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                if !cachedFiltered.isEmpty {
                    Text("\(cachedFiltered.count)")
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .semibold))
                        .foregroundColor(.white.opacity(0.55))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                // Guaranteed results -> keyboard bridge.
                Button {
                    focusedKeyID = keyboardEntryKeyID
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "keyboard")
                            .font(.system(size: 24,
                                          weight: .semibold))
                        Text(store.tr("لوحة المفاتيح",
                                      "Keyboard"))
                            .font(WamdaTypography.font(
                                store.settings, size: 26,
                                weight: .semibold))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 24)
                    .frame(height: 58)
                }
                .buttonStyle(SearchGlassKeyStyle(
                    cornerRadius: 29, expands: false))
                .focused($keyboardButtonFocused)
            }

            filterChips

            if store.enabledAddons.isEmpty {
                searchEmptyState(
                    symbol: "magnifyingglass",
                    title: store.tr("لا توجد إضافات للبحث فيها",
                                    "No add-ons to search"),
                    message: store.tr(
                        "البحث يشتغل عبر كتالوجات إضافاتك. استورد إضافة أولًا من الإعدادات.",
                        "Search runs across your add-ons' catalogs. Import an add-on in Settings first."))
            } else if query.trimmingCharacters(
                in: .whitespaces).isEmpty {
                searchEmptyState(
                    symbol: "keyboard",
                    title: store.tr("ابدأ الكتابة",
                                    "Start typing"),
                    message: store.tr(
                        "اكتب من لوحة المفاتيح وستظهر النتائج هنا مع كل حرف.",
                        "Type on the keyboard and results will appear here with every letter."))
            } else if isSearching && results.isEmpty {
                VStack(spacing: 24) {
                    ProgressView()
                        .tint(.white)
                    Text(store.tr("جارٍ البحث…", "Searching…"))
                        .font(WamdaTypography.font(
                            store.settings,
                            size: WamdaMetrics.bodySize,
                            weight: .semibold))
                        .foregroundColor(.white.opacity(0.65))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity)
            } else if searchedOnce && results.isEmpty
                        && !isSearching {
                searchEmptyState(
                    symbol: "magnifyingglass",
                    title: store.tr("ما لقينا شيئًا",
                                    "No results"),
                    message: store.tr(
                        "جرّب كلمة ثانية، أو تأكد أن إضافاتك تدعم البحث.",
                        "Try another term, or check that your add-ons support search."))
            } else if !results.isEmpty && cachedFiltered.isEmpty
                        && !isSearching {
                searchEmptyState(
                    symbol: "line.3.horizontal.decrease.circle",
                    title: store.tr("لا نتائج بهذا الفلتر",
                                    "Nothing matches this filter"),
                    message: store.tr(
                        "جرّب تصنيفًا ثانيًا أو امسح الفلتر لعرض كل النتائج.",
                        "Try another genre, or clear the filter to see all results."))
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: sideBySidePosterColumns(store),
                        spacing: WamdaMetrics.rowSpacing
                    ) {
                        ForEach(cachedFiltered,
                                id: \.typeScopedID) { meta in
                            NavigationLink(value: meta) {
                                PosterCard(meta: meta)
                            }
                            .buttonStyle(
                                WamdaPosterFocusButtonStyle())
                            .focused($focusedResultID,
                                     equals: meta.typeScopedID)
                        }
                    }
                    // Room for the focus scale/ring so the
                    // scroll view does not clip them.
                    .padding(.horizontal, 14)
                    .padding(.top, 14)
                    .padding(.bottom, 40)
                    // LTR grid geometry (RTL focus fix, see
                    // PosterRow); card text stays RTL-aware.
                    .environment(\.layoutDirection, .leftToRight)
                }
                .focusSection()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .topLeading)
        .focusSection()
    }

    /// Type (الكل/أفلام/مسلسلات) + genre filter chips.
    /// Focusable white-glass pills; the selected one inverts
    /// solid white like the keyboard keys.
    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                filterChip(
                    id: "chip-all",
                    title: store.tr("الكل", "All"),
                    selected: typeFilter == nil
                        && genreFilter == nil) {
                    typeFilter = nil
                    genreFilter = nil
                }
                filterChip(
                    id: "chip-movie",
                    title: store.tr("أفلام", "Movies"),
                    selected: typeFilter == "movie") {
                    typeFilter = typeFilter == "movie"
                        ? nil : "movie"
                }
                filterChip(
                    id: "chip-series",
                    title: store.tr("مسلسلات", "Series"),
                    selected: typeFilter == "series") {
                    typeFilter = typeFilter == "series"
                        ? nil : "series"
                }
                ForEach(cachedGenres) { genre in
                    filterChip(
                        id: "chip-genre-" + genre.key,
                        title: genre.label,
                        selected: genreFilter == genre.key) {
                        genreFilter = genreFilter == genre.key
                            ? nil : genre.key
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
        }
        .padding(.horizontal, -14)
        .padding(.vertical, -14)
        .focusSection()
    }

    private func filterChip(id: String, title: String,
                            selected: Bool,
                            action: @escaping () -> Void)
        -> some View {
        Button(action: action) {
            Text(title)
                .font(WamdaTypography.font(
                    store.settings, size: 26,
                    weight: selected ? .bold : .semibold))
                .lineLimit(1)
                .padding(.horizontal, 26)
                .frame(height: 58)
        }
        .buttonStyle(SearchFilterChipStyle(selected: selected))
        .focused($focusedChipID, equals: id)
        .accessibilityAddTraits(
            selected ? [.isSelected] : [])
    }

    /// Compact empty state sized for the results column
    /// (EmptyStateView assumes the full screen width).
    private func searchEmptyState(symbol: String,
                                  title: String,
                                  message: String)
        -> some View {
        VStack(spacing: 22) {
            Image(systemName: symbol)
                .font(.system(size: 64))
                .foregroundColor(.white.opacity(0.55))
            Text(title)
                .font(WamdaTypography.displayFont(
                    store.settings, size: 40, weight: .bold))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text(message)
                .font(WamdaTypography.font(
                    store.settings,
                    size: WamdaMetrics.bodySize))
                .foregroundColor(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(44)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frostedGlass(cornerRadius: 32)
    }

    /// Arabic search normalization: hamza/alef forms,
    /// ة/ه, ى/ي, ؤ/و, ئ/ي, diacritics and tatweel all fold
    /// to one spelling. Add-on search is server-side exact
    /// text, so «احمد» never matched «أحمد» (and vice versa).
    private static func normalizedArabic(
        _ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0622, 0x0623, 0x0625, 0x0671:
                result.append("ا")          // آ أ إ ٱ
            case 0x0629: result.append("ه") // ة
            case 0x0649: result.append("ي") // ى
            case 0x0624: result.append("و") // ؤ
            case 0x0626: result.append("ي") // ئ
            case 0x0640, 0x064B...0x0652, 0x0670:
                break                        // tatweel/diacritics
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private func runSearch() {
        searchTask?.cancel()
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { return }
        searchTask = Task { @MainActor in await search(term: term) }
    }

    /// Parallel search across every search-capable catalog of
    /// every enabled add-on (up to 4 at a time), publishing as
    /// results land instead of waiting for the slowest add-on.
    private func search(term: String) async {
        searchGeneration += 1
        let generation = searchGeneration
        isSearching = true
        searchedOnce = true
        // Keep previous results on screen while the new query
        // loads — blanking on every keystroke felt like lag.

        struct SearchJob {
            var addon: InstalledAddon
            var type: String
            var catalogID: String
            var term: String
        }
        // Search BOTH spellings when normalization changes
        // the query: titles stored with hamza match the
        // typed form, titles stored plain match the folded
        // form. Results merge/de-duplicate below.
        let normalized = Self.normalizedArabic(term)
        let terms = normalized == term
            ? [term] : [term, normalized]
        var jobs: [SearchJob] = []
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? []
            where catalog.supportsSearch {
                for variant in terms {
                    jobs.append(SearchJob(
                        addon: addon, type: catalog.type,
                        catalogID: catalog.id, term: variant))
                }
            }
        }

        guard !jobs.isEmpty else {
            // No search-capable catalogs: previous results
            // are stale, not a fallback.
            if generation == searchGeneration {
                results = []
                isSearching = false
            }
            return
        }
        let client = store.addonClient
        var found: [MetaPreview] = []
        var indexByID: [String: Int] = [:]
        await withTaskGroup(of: [MetaPreview].self) { group in
            var iterator = jobs.makeIterator()
            func enqueueNext() {
                guard let job = iterator.next() else { return }
                group.addTask {
                    (try? await client.catalog(
                        addon: job.addon, type: job.type,
                        catalogID: job.catalogID,
                        extra: ["search": job.term])) ?? []
                }
            }
            for _ in 0..<min(4, jobs.count) { enqueueNext() }
            for await items in group {
                if Task.isCancelled
                    || generation != searchGeneration {
                    group.cancelAll()
                    break
                }
                // Merge duplicates field-by-field (Arabic
                // wins): first-answer-wins kept the English
                // copy when a later catalog had the Arabic one.
                for item in items {
                    // Type-scoped: a movie and series sharing
                    // an id are two results, not one merged
                    // chimera (and duplicate ForEach ids).
                    if let index = indexByID[item.typeScopedID] {
                        found[index] = AddonClient.mergedPreview(
                            found[index], item)
                    } else {
                        indexByID[item.typeScopedID] = found.count
                        found.append(item)
                    }
                }
                // Publish progressively; drop stale generations.
                if generation == searchGeneration,
                   query.trimmingCharacters(
                    in: .whitespaces) == term {
                    results = store.kidsFiltered(found)
                }
                enqueueNext()
            }
        }
        guard generation == searchGeneration else { return }
        isSearching = false
    }
}

/// Frosted-glass key with a WHITE focus treatment (solid white
/// fill, black glyph, slight scale) — deliberately not
/// WamdaFocusButtonStyle, whose ring is the amber accent.
/// The label must not set its own foreground colour; this
/// style owns it so focus can invert it.
private struct SearchGlassKeyStyle: ButtonStyle {
    var cornerRadius: CGFloat = 16
    /// Keys fill their row cell; pills size to their label.
    var expands: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        KeyBody(configuration: configuration,
                cornerRadius: cornerRadius,
                expands: expands)
    }

    private struct KeyBody: View {
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration
        let cornerRadius: CGFloat
        let expands: Bool

        var body: some View {
            configuration.label
                .foregroundColor(isFocused ? .black : .white)
                .frame(maxWidth: expands ? .infinity : nil,
                       maxHeight: expands ? .infinity : nil)
                .background {
                    if isFocused {
                        RoundedRectangle(
                            cornerRadius: cornerRadius,
                            style: .continuous)
                            .fill(Color.white)
                    } else {
                        // The shared app glass recipe.
                        FrostedGlassBackground(
                            cornerRadius: cornerRadius,
                            showsShadow: false)
                    }
                }
                .shadow(color: isFocused
                        ? .white.opacity(0.30) : .clear,
                        radius: 16, y: 4)
                .focusEffectDisabled()
                .scaleEffect(configuration.isPressed
                             ? 0.96
                             : (isFocused ? 1.06 : 1))
                .animation(.easeOut(duration: 0.16),
                           value: isFocused)
                .animation(.easeOut(duration: 0.10),
                           value: configuration.isPressed)
        }
    }
}

/// White ring + scale for result posters (no amber accent).
/// Filter chip: white-glass pill, solid white when selected
/// (and on focus), black text — same language as the keys.
private struct SearchFilterChipStyle: ButtonStyle {
    var selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        ChipBody(configuration: configuration, selected: selected)
    }

    private struct ChipBody: View {
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration
        let selected: Bool

        var body: some View {
            let inverted = isFocused || selected
            configuration.label
                .foregroundColor(inverted ? .black : .white)
                .background {
                    if inverted {
                        Capsule().fill(Color.white)
                    } else {
                        FrostedGlassBackground(cornerRadius: 29,
                                           showsShadow: false)
                    }
                }
                .shadow(color: isFocused
                        ? .white.opacity(0.30) : .clear,
                        radius: 14, y: 4)
                .focusEffectDisabled()
                .scaleEffect(configuration.isPressed
                             ? 0.96
                             : (isFocused ? 1.06 : 1))
                .animation(.easeOut(duration: 0.16),
                           value: isFocused)
        }
    }
}

// MARK: - قائمتي (My List: local list unified with Trakt watchlist)

struct MyListView: View {
    @EnvironmentObject private var store: AppStore
    /// Default focus: first poster; restored after detail.
    @FocusState private var focusedItemID: String?
    @State private var lastFocusedItemID: String?

    /// Cached: sorting/mapping/filtering the whole list on
    /// every body pass made focus moves pay for it.
    @State private var items: [MetaPreview] = []

    private func refreshItems() {
        var list = store.myListItems
        list.sort { ($0.addedAt ?? 0) > ($1.addedAt ?? 0) }
        items = store.kidsFiltered(list.map {
            MetaPreview(id: $0.metaID, type: $0.type, name: $0.name,
                        poster: $0.poster,
                        background: $0.background)
        }).deduplicatedByTypeScopedID(limit: 300)
        // Focused poster removed (context menu / detail):
        // land on the first remaining poster, not nil.
        if let focusedItemID,
           !items.contains(where: {
               $0.typeScopedID == focusedItemID
           }) {
            let firstID = items.first?.typeScopedID
            DispatchQueue.main.async {
                if self.focusedItemID == focusedItemID {
                    self.focusedItemID = firstID
                }
            }
        }
    }

    var body: some View {
        Group {
            if items.isEmpty {
                EmptyStateView(
                    symbol: "bookmark",
                    title: store.tr("قائمتك فارغة", "Your list is empty"),
                    message: store.tr(
                        "أضف أعمالك من صفحة التفاصيل بزر «أضف لقائمتي»، أو اضغط مطولًا على أي بوستر. قائمتك مرتبطة تلقائيًا بقائمة Trakt (watchlist) إذا ربطت حسابك، فتظهر في Infuse بعد.",
                        "Add titles from their detail page with Add to My List, or long-press any poster. Your list syncs automatically with your Trakt watchlist when connected, so it shows in Infuse too."),
                    actionTitle: store.tr("الرئيسية", "Home"),
                    action: {
                        store.requestedAppSection = "home"
                    })
            } else {
                ScrollView {
                    VStack(alignment: .leading,
                           spacing: WamdaMetrics.rowSpacing) {
                        Text(store.tr("قائمتي", "My List"))
                            .font(WamdaTypography.displayFont(
                                store.settings, size: 48,
                                weight: .bold))
                            .foregroundColor(
                                store.palette.primaryText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        LazyVGrid(
                            columns: sideBySidePosterColumns(store),
                            spacing: WamdaMetrics.rowSpacing) {
                            ForEach(items,
                                    id: \.typeScopedID) { meta in
                                NavigationLink(value: meta) {
                                    PosterCard(meta: meta)
                                }
                                .buttonStyle(
                                    WamdaPosterFocusButtonStyle())
                                .focused($focusedItemID,
                                         equals: meta.typeScopedID)
                            }
                        }
                        .environment(\.layoutDirection, .leftToRight)
                    }
                    .padding(.horizontal, WamdaMetrics.sideMargin)
                    .padding(.top, WamdaMetrics.verticalMargin)
                    .padding(.bottom, WamdaMetrics.verticalMargin)
                }
                .focusSection()
                .onChange(of: focusedItemID) { _, newValue in
                    if let newValue {
                        lastFocusedItemID = newValue
                    }
                }
                .onAppear {
                    refreshItems()
                    // Restore the last poster after detail;
                    // first entry lands on the first poster.
                    Task { @MainActor in
                        if let lastFocusedItemID,
                           items.contains(where: {
                               $0.typeScopedID
                                   == lastFocusedItemID
                           }) {
                            focusedItemID = lastFocusedItemID
                        } else {
                            focusedItemID =
                                items.first?.typeScopedID
                        }
                    }
                }
            }
        }
        .onAppear { refreshItems() }
        .onChange(of: store.activeProfileID) { _, _ in
            lastFocusedItemID = nil
            focusedItemID = nil
            refreshItems()
        }
        .onChange(of: store.activeProfile.isKidsProfile) {
            _, _ in refreshItems()
        }
        .onChange(of: store.activeProfile.library.count) {
            _, _ in refreshItems()
        }
        .onChange(of: store.activeProfile.watchlist.count) {
            _, _ in refreshItems()
        }
    }
}


// MARK: - Person works (أعمال الشخص)

struct PersonWorksView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let person: PersonRef
    @State private var works: [MetaPreview] = []
    @State private var loaded = false
    /// Person+profile the works were loaded for: returning
    /// from a detail page must not refetch/reorder, and a
    /// profile switch must not show the old profile's works.
    @State private var loadedKey: String?
    /// Default focus: first work; restored after detail.
    @FocusState private var focusedWorkID: String?
    @FocusState private var closeFocused: Bool
    @State private var lastFocusedWorkID: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: WamdaMetrics.rowSpacing) {
                HStack(spacing: WamdaMetrics.rowSpacing) {
                    PosterImage(urlString: person.photoURL,
                                title: person.name,
                                maxPixelSize: 520)
                        .frame(width: WamdaMetrics.castCardWidth,
                               height: WamdaMetrics.castCardHeight)
                        .cornerRadius(20)
                    VStack(alignment: .leading, spacing: 16) {
                        Text(person.name)
                            .font(WamdaTypography.displayFont(
                                store.settings, size: 52,
                                weight: .bold))
                            .foregroundColor(store.palette.primaryText)
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                        Text(store.tr("أعماله", "Works"))
                            .font(WamdaTypography.font(
                                store.settings, size: 30))
                            .foregroundColor(store.palette.secondaryText)
                    }
                    Spacer()
                    // Always a focusable way out: loading and
                    // empty states had nothing focusable.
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
                if !loaded {
                    ProgressView()
                } else if works.isEmpty {
                    Text(store.tr(
                        "ما لقينا أعمالًا لهذا الشخص من إضافاتك. الفيلموغرافيا الكاملة تظهر إذا حفظت توكن TMDB في قسم المزامنة؛ بدونها نبحث بالاسم في كتالوجات إضافاتك فقط.",
                        "No works found from your add-ons. A full filmography needs a TMDB token in Sync; otherwise we search your add-on catalogs by name only."))
                        .font(WamdaTypography.font(
                            store.settings, size: WamdaMetrics.bodySize))
                        .foregroundColor(store.palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 1500, alignment: .leading)
                } else {
                    LazyVGrid(
                        columns: WamdaMetrics.posterGridColumns(store.settings),
                        spacing: WamdaMetrics.rowSpacing) {
                        ForEach(works,
                                id: \.typeScopedID) { meta in
                            NavigationLink(value: meta) {
                                PosterCard(meta: meta)
                            }
                            .buttonStyle(
                                WamdaPosterFocusButtonStyle())
                            .focused($focusedWorkID,
                                     equals: meta.typeScopedID)
                        }
                    }
                    .environment(\.layoutDirection, .leftToRight)
                }
            }
            .padding(.horizontal, WamdaMetrics.sideMargin)
            .padding(.top, WamdaMetrics.verticalMargin)
            .padding(.bottom, WamdaMetrics.verticalMargin)
        }
        .focusSection()
        .onChange(of: focusedWorkID) { _, newValue in
            if let newValue { lastFocusedWorkID = newValue }
        }
        .onAppear {
            if let lastFocusedWorkID,
               works.contains(where: {
                   $0.typeScopedID == lastFocusedWorkID
               }) {
                Task { @MainActor in
                    focusedWorkID = lastFocusedWorkID
                }
            } else if loaded, works.isEmpty {
                Task { @MainActor in closeFocused = true }
            }
        }
        .background(store.palette.background.ignoresSafeArea())
        .onExitCommand { dismiss() }
        .task(id: person.id + "|" + store.activeProfileID) {
            let key = person.id + "|" + store.activeProfileID
            guard loadedKey != key else { return }
            loaded = false
            works = []
            let fetched = await DiscoveryService.personWorks(
                person, store: store)
            guard !Task.isCancelled else { return }
            works = fetched.deduplicatedByTypeScopedID(
                limit: 120)
            loaded = true
            loadedKey = key
            if focusedWorkID == nil, lastFocusedWorkID == nil {
                if let first = works.first {
                    focusedWorkID = first.typeScopedID
                } else {
                    closeFocused = true
                }
            }
        }
    }
}

// MARK: - Server comparison table (مقارنة السيرفرات)

struct ServerComparisonView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let streams: [RankedStream]
    let arabicSubtitles: Bool?
    var onPick: (RankedStream) -> Void
    /// Default focus: first playable source row.
    @FocusState private var focusedStreamID: String?
    @FocusState private var closeFocused: Bool

    init(streams: [RankedStream],
         arabicSubtitles: Bool?,
         onPick: @escaping (RankedStream) -> Void) {
        // Duplicate stream ids from one add-on collided in
        // ForEach/focus; keep the first (best-ranked) copy.
        var seen = Set<String>()
        self.streams = streams.filter {
            seen.insert($0.id).inserted
        }
        self.arabicSubtitles = arabicSubtitles
        self.onPick = onPick
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack {
                    Text(store.tr("مقارنة المصادر",
                                  "Source Comparison"))
                        .font(WamdaTypography.displayFont(
                            store.settings, size: 42, weight: .bold))
                        .foregroundColor(store.palette.primaryText)
                    Spacer()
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
                if streams.isEmpty {
                    Text(store.tr(
                        "لا توجد مصادر لمقارنتها بعد.",
                        "No sources to compare yet."))
                        .font(WamdaTypography.font(
                            store.settings,
                            size: WamdaMetrics.bodySize))
                        .foregroundColor(
                            store.palette.secondaryText)
                }
                Text(store.tr(
                    "البيانات مستخرجة من أسماء الروابط كما ترسلها إضافاتك؛ الفراغ يعني أن الإضافة ما ذكرته. الترجمة العربية على مستوى العنوان، مو كل رابط لحاله.",
                    "Data is parsed from stream names as your add-ons send them; blank means the add-on didn't state it. Arabic subtitles are title-level, not per-stream."))
                    .font(WamdaTypography.font(store.settings,
                                               size: WamdaMetrics.captionSize))
                    .foregroundColor(store.palette.secondaryText)

                // Header row
                comparisonRow(
                    cells: [store.tr("المصدر", "Source"),
                            store.tr("الجودة", "Quality"),
                            store.tr("الحجم", "Size"),
                            store.tr("الصوت", "Audio"),
                            "HDR",
                            store.tr("الترجمة", "Subtitles")],
                    isHeader: true)
                ForEach(streams) { ranked in
                    Button {
                        // Never disabled (unfocusable on tvOS and
                        // breaks the focus path); unplayable rows
                        // simply don't pick.
                        if ranked.stream.isPlayable
                            || ranked.stream.isDebridResolvable {
                            onPick(ranked)
                        }
                    } label: {
                        AccentFocusRing(palette: store.palette,
                                        cornerRadius: 14) {
                        comparisonRow(cells: [
                            ranked.addonName,
                            [ranked.info.qualityLabel,
                             ranked.info.isRemux ? "Remux" : ""]
                                .filter { !$0.isEmpty }
                                .joined(separator: " "),
                            ranked.info.sizeGB.map {
                                String(format: "%.1f GB", $0)
                            } ?? "—",
                            ranked.info.audioLabel.isEmpty
                                ? "—" : ranked.info.audioLabel,
                            ranked.info.hdr.label.isEmpty
                                ? "—" : ranked.info.hdr.label,
                            subtitleCell(ranked)
                        ], isHeader: false)
                        }
                    }
                    .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                    .focused($focusedStreamID, equals: ranked.id)
                }
            }
            .padding(.horizontal, WamdaMetrics.sideMargin)
            .padding(.top, WamdaMetrics.verticalMargin)
            .padding(.bottom, WamdaMetrics.verticalMargin)
        }
        .focusSection()
        .onAppear {
            Task { @MainActor in
                if streams.isEmpty {
                    closeFocused = true
                } else {
                    focusedStreamID = streams.first(where: {
                        $0.stream.isPlayable
                            || $0.stream.isDebridResolvable
                    })?.id ?? streams.first?.id
                }
            }
        }
        .background(store.palette.background.ignoresSafeArea())
    }

    private func subtitleCell(_ ranked: RankedStream) -> String {
        if ranked.info.languageHints.contains("ar") {
            return store.tr("عربي مذكور", "Arabic stated")
        }
        if arabicSubtitles == true {
            return store.tr("عربية متوفرة للعنوان",
                            "Arabic available for title")
        }
        return "—"
    }

    private func comparisonRow(cells: [String],
                               isHeader: Bool) -> some View {
        HStack(spacing: 16) {
            ForEach(cells.indices, id: \.self) { index in
                Text(cells[index].isEmpty ? "—" : cells[index])
                    .font(WamdaTypography.font(
                        store.settings,
                        size: isHeader
                            ? WamdaMetrics.captionSize
                            : WamdaMetrics.bodySize,
                        weight: isHeader ? .bold : .medium))
                    .foregroundColor(isHeader
                                     ? store.palette.secondaryText
                                     : store.palette.primaryText)
                    .lineLimit(2)
                    // Column widths fit 1920 with the 90pt
                    // side margins (340 + 5x228 + spacing).
                    .frame(width: index == 0 ? 340 : 228,
                           alignment: .leading)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .frame(minHeight: WamdaMetrics.chipMinHeight)
        .background(isHeader ? Color.clear : store.palette.surface)
        .cornerRadius(14)
    }
}

// MARK: - وش أشوف الليلة؟

struct TonightView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var minutes = 120
    @State private var mood: TonightMood = .any
    @State private var pick: MetaPreview?
    @State private var tried = false
    /// Default focus: the Suggest button (pickers are one
    /// move left from it; the pick card is one move down).
    @FocusState private var suggestFocused: Bool
    @FocusState private var pickFocused: Bool
    @State private var lastFocusWasPick = false

    private func moodLabel(_ mood: TonightMood) -> String {
        switch mood {
        case .any: return store.tr("أي شي", "Anything")
        case .action: return store.tr("أكشن", "Action")
        case .comedy: return store.tr("كوميديا", "Comedy")
        case .drama: return store.tr("دراما", "Drama")
        case .thriller: return store.tr("إثارة", "Thriller")
        case .family: return store.tr("عائلي", "Family")
        case .horror: return store.tr("رعب", "Horror")
        }
    }

    var body: some View {
        NavigationStack {
        ScrollView {
            VStack(alignment: .leading, spacing: WamdaMetrics.rowSpacing) {
                HStack(spacing: 28) {
                    Text(store.tr("وش أشوف الليلة؟",
                                  "What Should I Watch Tonight?"))
                        .font(WamdaTypography.displayFont(
                            store.settings, size: 52, weight: .bold))
                        .foregroundColor(store.palette.primaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Spacer()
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
                }
                HStack(spacing: 28) {
                    Picker(store.tr("الوقت المتاح", "Time Available"),
                           selection: $minutes) {
                        Text(store.tr("٤٥ دقيقة", "45 min")).tag(45)
                        Text(store.tr("ساعة ونص", "1.5 h")).tag(90)
                        Text(store.tr("ساعتين", "2 h")).tag(120)
                        Text(store.tr("٣ ساعات+", "3 h+")).tag(200)
                    }
                    .frame(width: 560)
                    Picker(store.tr("المزاج", "Mood"),
                           selection: $mood) {
                        ForEach(TonightMood.allCases) { option in
                            Text(moodLabel(option)).tag(option)
                        }
                    }
                    .frame(width: 560)
                    Button {
                        tried = true
                        pick = DiscoveryService.tonightPick(
                            store: store, minutes: minutes,
                            mood: mood, excluding: pick?.id)
                    } label: {
                        Label(pick == nil
                              ? store.tr("اقترح لي", "Suggest")
                              : store.tr("غيّره", "Reshuffle"),
                              systemImage: "shuffle")
                            .font(WamdaTypography.font(
                                store.settings, size: 30,
                                weight: .bold))
                            .foregroundColor(
                                store.palette.primaryText)
                            .lineLimit(1)
                            .padding(.horizontal, 36)
                            .frame(minHeight: WamdaMetrics.chipMinHeight)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(.ultraThinMaterial
                                        .opacity(0.72)))
                            .overlay(
                                Capsule(style: .continuous)
                                    .stroke(Color.white.opacity(0.28),
                                            lineWidth: 1.5))
                    }
                    .buttonStyle(WamdaFocusButtonStyle(
                        cornerRadius: 40, scale: 1.07))
                    .focused($suggestFocused)
                    Spacer()
                }
                if let pick {
                    NavigationLink(value: pick) {
                        HStack(spacing: WamdaMetrics.rowSpacing) {
                            PosterImage(urlString: pick.poster,
                                        title: pick.name,
                                        fallbackURLString: pick.background,
                                        maxPixelSize: 1020)
                                .frame(width: WamdaMetrics.posterWidth(store.settings),
                               height: WamdaMetrics.posterHeight(store.settings))
                                .cornerRadius(22)
                            VStack(alignment: .leading, spacing: 18) {
                                Text(pick.name)
                                    .font(WamdaTypography.displayFont(
                                        store.settings, size: 46,
                                        weight: .bold))
                                    .foregroundColor(
                                        store.palette.primaryText)
                                if let rating = pick.imdbRating?.value {
                                    IMDbStarRating(
                                        text: String(
                                            format: "%.1f", rating),
                                        size: 30)
                                        .foregroundColor(
                                            store.palette.primaryText)
                                        .font(WamdaTypography.font(
                                            store.settings, size: 30,
                                            weight: .bold))
                                }
                                if let genres = pick.genres,
                                   !genres.isEmpty {
                                    Text(genres.joined(separator: "، "))
                                        .font(WamdaTypography.font(
                                            store.settings, size: 27))
                                        .foregroundColor(
                                            store.palette.secondaryText)
                                }
                                if let description = pick.description {
                                    Text(description)
                                        .font(WamdaTypography.font(
                                            store.settings, size: 27))
                                        .foregroundColor(
                                            store.palette.secondaryText)
                                        .lineLimit(5)
                                        .frame(maxWidth: 1000,
                                               alignment: .leading)
                                }
                                Text(store.tr(
                                    "اضغط لفتح صفحة العمل والتشغيل",
                                    "Select to open and play"))
                                    .font(WamdaTypography.font(
                                        store.settings, size: WamdaMetrics.bodySize,
                                        weight: .semibold))
                                    .foregroundColor(
                                        store.palette.primaryText)
                            }
                            Spacer()
                        }
                        .padding(36)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .frostedGlass(cornerRadius: 24)
                    }
                    .buttonStyle(WamdaFocusButtonStyle(
                        cornerRadius: 24, scale: 1.02))
                    .focused($pickFocused)
                } else if tried {
                    Text(store.tr(
                        "قائمتك فارغة أو كلها مشاهَدة. أضف عناوين لقائمتك أولًا وبرجع أقترح منها.",
                        "Your list is empty or all watched. Add titles to your list first."))
                        .font(WamdaTypography.font(
                            store.settings, size: 27))
                        .foregroundColor(store.palette.secondaryText)
                } else {
                    Text(store.tr(
                        "اختر وقتك ومزاجك، وبقترح عليك من قائمتك حسب المدة والتصنيف والتقييم.",
                        "Pick your time and mood; I'll suggest from your list by runtime, genre, and rating."))
                        .font(WamdaTypography.font(
                            store.settings, size: 27))
                        .foregroundColor(store.palette.secondaryText)
                }
            }
            .padding(.horizontal, WamdaMetrics.sideMargin)
            .padding(.top, WamdaMetrics.verticalMargin)
            .padding(.bottom, WamdaMetrics.verticalMargin)
        }
        .focusSection()
        .defaultFocus($suggestFocused, true)
        .onChange(of: pickFocused) { _, focused in
            if focused { lastFocusWasPick = true }
        }
        .onChange(of: suggestFocused) { _, focused in
            if focused { lastFocusWasPick = false }
        }
        .onAppear {
            Task { @MainActor in
                if pick != nil, lastFocusWasPick {
                    pickFocused = true
                } else {
                    suggestFocused = true
                }
            }
        }
        .background(store.palette.background.ignoresSafeArea())
        .onChange(of: store.activeProfileID) { _, _ in
            // A pick from the previous profile's list must
            // not stay on screen (or open) in this one.
            pick = nil
            tried = false
            lastFocusWasPick = false
        }
        .onChange(of: store.activeProfile.isKidsProfile) {
            _, _ in
            pick = nil
            tried = false
            lastFocusWasPick = false
        }
        .navigationDestination(for: MetaPreview.self) { meta in
            DetailView(preview: meta)
        }
        }
    }
}
