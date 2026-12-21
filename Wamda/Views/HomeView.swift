import SwiftUI

/// Home screen: optional hero banner + configurable rows.
/// Row order/visibility/custom rows come from settings; catalog rows are
/// fetched from the user's installed add-ons.
struct HomeView: View {
    @EnvironmentObject private var store: AppStore
    @State private var rowItems: [String: [MetaPreview]] = [:]
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var recommendations: [MetaPreview] = []
    // Poster-focus trailer preview (hero area)
    @State private var previewItem: MetaPreview?
    /// Origin-style hero follows the focused poster.
    @State private var focusedItem: MetaPreview?
    @State private var previewTrailer: AddonStream?
    @State private var previewTask: Task<Void, Never>?
    @State private var showTonight = false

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
        // Continue Watching stays prominent, like Origin's board.
        return filtered.sorted {
            ($0.kind == .continueWatching ? 0 : 1)
                < ($1.kind == .continueWatching ? 0 : 1)
        }
    }

    private var heroItem: MetaPreview? {
        for row in visibleRows {
            if let first = rowItems[row.id]?.first { return first }
        }
        return nil
    }

    var body: some View {
        Group {
            if store.enabledAddons.isEmpty {
                onboardingCard
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 44) {
                        if let previewItem, previewTrailer != nil {
                            heroBanner(previewItem)
                        } else if store.settings.showHeroBanner,
                                  let hero = focusedItem ?? heroItem {
                            heroBanner(hero)
                        }
                        HStack(spacing: 24) {
                            Button {
                                showTonight = true
                            } label: {
                                Label(store.tr("وش أشوف الليلة؟",
                                               "What Tonight?"),
                                      systemImage: "moon.stars.fill")
                                    .font(.system(size: 30,
                                                  weight: .bold))
                                    .padding(.horizontal, 30)
                                    .padding(.vertical, 16)
                                    .background(store.palette.surface)
                                    .cornerRadius(16)
                            }
                            .buttonStyle(.plain)
                            .foregroundColor(store.palette.accent)
                            Spacer()
                        }
                        .padding(.horizontal, 60)
                        if let loadError {
                            Text(loadError)
                                .foregroundColor(.red)
                                .padding(.horizontal, 60)
                        }
                        ForEach(visibleRows) { row in
                            let items = store.kidsFiltered(
                                rowItems[row.id] ?? [])
                            // Hide empty smart rows.
                            if !(row.id.hasPrefix("row.smart.")
                                 && items.isEmpty) {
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
                                    recommendations))
                        }
                    }
                    .padding(.vertical, 40)
                }
                .focusSection()
            }
        }
        .task(id: store.addons.map(\.manifestURL).joined(separator: ",")) {
            await loadRows()
        }
        .sheet(isPresented: $showTonight) {
            TonightView().environmentObject(store)
        }
        .onDisappear { stopPreview() }
        .task {
            // Refresh Trakt progress (incl. Infuse) when entering Home;
            // throttled inside TraktService.
            await store.trakt.pullSync()
            await loadRows()
            await loadRecommendations()
        }
    }

    private func heroBanner(_ meta: MetaPreview) -> some View {
        NavigationLink(value: meta) {
            ZStack(alignment: .bottomLeading) {
                PosterImage(urlString: meta.background ?? meta.poster, title: meta.name, kind: .backdrop)
                    .frame(height: 520)
                if previewItem?.id == meta.id,
                   let trailer = previewTrailer,
                   let url = trailer.url.flatMap(URL.init(string:)) {
                    TrailerPreviewView(url: url,
                                       headers: trailer.requestHeaders)
                        .frame(height: 520)
                        .transition(.opacity)
                }
                LinearGradient(
                    colors: [.clear, store.palette.background.opacity(0.95)],
                    startPoint: .center, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 12) {
                    Text(meta.name)
                        .font(.system(size: 64, weight: .bold,
                                      design: store.settings.fontChoice.design))
                        .foregroundColor(.white)
                        .lineLimit(2)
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
                        }
                        if let rating = meta.imdbRating {
                            Label(String(format: "%.1f", rating.value),
                                  systemImage: "star.fill")
                                .foregroundColor(store.palette.accent)
                        }
                    }
                    .font(.system(size: 27, weight: .semibold))
                    .foregroundColor(.white.opacity(0.92))
                    if let description = meta.description {
                        Text(description)
                            .lineLimit(2)
                            .foregroundColor(Color.white.opacity(0.85))
                            .frame(maxWidth: 1100, alignment: .leading)
                    }
                }
                .padding(48)
            }
            .cornerRadius(24)
            .padding(.horizontal, 60)
        }
        .buttonStyle(.card)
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
                Image(systemName: "sparkles")
                    .font(.system(size: 84, weight: .semibold))
                    .foregroundColor(store.palette.accent)
            }
            VStack(spacing: 14) {
                Text(store.tr("أهلًا بك في ومضة",
                              "Welcome to Wamda"))
                    .font(.system(size: 60, weight: .bold,
                                  design: store.settings
                                      .fontChoice.design))
                    .foregroundColor(store.palette.primaryText)
                Text(store.tr(
                    "ومضة تجي فارغة بدون أي محتوى أو مصادر — مثل Stremio Origin. المحتوى يجي من إضافاتك أنت، وبمجرد ما تضيف إضافة بتظهر كتالوجاتها وأفلامها ومسلسلاتها هنا.",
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
                    .padding(.horizontal, 48)
                    .padding(.vertical, 22)
            }
            .buttonStyle(.borderedProminent)
            .tint(store.palette.accent)
            Text("https://…/manifest.json")
                .font(.system(size: 24, design: .monospaced))
                .foregroundColor(store.palette.secondaryText)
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

    /// Poster-focus preview: ~800 ms dwell plays the trailer muted
    /// in the hero area (direct streams only; YouTube-only trailers
    /// simply don't preview). No history/Trakt pollution.
    private func handlePosterFocus(_ item: MetaPreview?) {
        previewTask?.cancel()
        if let item {
            withAnimation(.easeInOut(duration: 0.25)) {
                focusedItem = item
            }
        }
        guard store.settings.posterFocusPreviewEnabled,
              let item else {
            stopPreview()
            return
        }
        if previewItem?.id == item.id, previewTrailer != nil {
            return
        }
        stopPreview()
        previewTask = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            let trailer = await DiscoveryService.directTrailer(
                for: item, store: store)
            guard !Task.isCancelled, let trailer else { return }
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
        guard store.trakt.isConnected else { return }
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

    private func loadRows() async {
        guard !store.enabledAddons.isEmpty, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        loadError = nil

        let client = AddonClient()
        for row in visibleRows {
            switch row.kind {
            case .continueWatching:
                // Continue items carry progress from Wamda playback and
                // from Trakt pulls (incl. Infuse), newest first. Library
                // items with legacy progress are merged in too.
                var seen = Set<String>()
                var items: [MetaPreview] = []
                for item in store.activeProfile.continueItems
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
                                name: $0.name, poster: $0.poster)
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
                guard let manifestURL = row.addonManifestURL,
                      let type = row.catalogType,
                      let catalogID = row.catalogID,
                      let addon = store.enabledAddons.first(
                        where: { $0.manifestURL == manifestURL }) else {
                    rowItems[row.id] = []
                    continue
                }
                do {
                    rowItems[row.id] = try await client.catalog(
                        addon: addon, type: type, catalogID: catalogID)
                } catch {
                    rowItems[row.id] = []
                    loadError = error.localizedDescription
                }
            }
        }
    }
}
