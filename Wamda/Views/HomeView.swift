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
        return rows.filter { row in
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
                EmptyStateView(
                    title: store.tr("ومضة جاهزة، بانتظار إضافاتك",
                                    "Wamda is ready — waiting for your add-ons"),
                    message: store.tr(
                        "التطبيق يأتي فارغًا بدون أي مصادر. روح للإعدادات ← الإضافات واستورد روابط إضافاتك، وبتظهر كتالوجاتها هنا.",
                        "The app ships empty with no sources. Go to Settings → Add-ons and import your add-on manifest URLs; their catalogs will appear here.")
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 44) {
                        if let previewItem, previewTrailer != nil {
                            heroBanner(previewItem)
                        } else if store.settings.showHeroBanner,
                                  let hero = heroItem {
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
                        .font(.system(size: 56, weight: .bold,
                                      design: store.settings.fontChoice.design))
                        .foregroundColor(.white)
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
