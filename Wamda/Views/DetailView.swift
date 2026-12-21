import SwiftUI
import AVFoundation
import AVKit

/// Detail page: meta from the source add-on (falling back to the preview),
/// episodes for series, and streams aggregated across all enabled add-ons.
struct DetailView: View {
    @EnvironmentObject private var store: AppStore
    let preview: MetaPreview

    @State private var detail: MetaDetail?
    @State private var streamGroups: [(addon: InstalledAddon, streams: [AddonStream])] = []
    @State private var subtitles: [AddonSubtitle] = []
    @State private var selectedVideoID: String?
    @State private var isLoadingStreams = false
    @State private var playback: PlaybackRequest?
    @State private var externalPlayerMessage: String?
    @State private var sortOrder: StreamSortOrder = .smart
    @State private var sortOrderLoaded = false
    @State private var qualityFilter: Int? = nil   // qualityRank
    @State private var hdrFilter: HDRKind? = nil
    @State private var ratings: [TitleRating] = []
    @FocusState private var trailerTileFocused: Bool
    @State private var trailerPreviewActive = false
    @State private var trailerFocusTask: Task<Void, Never>?
    @State private var trailerNote: String?
    @State private var selectedSeason: Int?
    // Discovery extras (cast / similar / Arabic subtitles)
    @State private var castMembers: [PersonCredit] = []
    @State private var castLoaded = false
    @State private var similarTitles: [MetaPreview] = []
    @State private var similarLoaded = false
    @State private var arabicSubtitles: Bool? = nil
    @State private var showComparison = false
    @State private var speedTestText: String?
    @State private var speedTesting = false
    /// تخطي النهاية asked for the next episode: auto-play its best
    /// stream as soon as its streams finish loading.
    @State private var pendingAutoPlayNext = false
    /// Chosen subtitle file URL (اختيار ملف الترجمة); nil = automatic
    /// preferred-language sync. Restored from per-title memory.
    @State private var selectedSubtitleURL: String?
    @State private var subtitleChoiceLoaded = false

    /// Direct-URL trailer from add-on meta, if any.
    private var directTrailer: AddonStream? {
        detail?.trailerStreams?.first { $0.isPlayable }
    }
    /// YouTube-only trailer id (no direct playback route in-app).
    private var youtubeTrailerID: String? {
        detail?.trailerStreams?.first { $0.ytId != nil }?.ytId
    }
    private var hasTrailer: Bool {
        directTrailer != nil || youtubeTrailerID != nil
    }

    private var rankedStreams: [RankedStream] {
        StreamRanker.rank(groups: streamGroups, settings: store.settings)
    }

    private var displayedStreams: [RankedStream] {
        var items = rankedStreams
        if let qualityFilter {
            items = items.filter { $0.info.qualityRank == qualityFilter }
        }
        if let hdrFilter {
            items = items.filter { $0.info.hdr == hdrFilter }
        }
        return StreamRanker.sorted(items, order: sortOrder)
    }

    private var bestStream: RankedStream? {
        // Server memory: if last chosen signature is available again
        // and passes auto filters, prefer it (auto-restore).
        if let memory = store.serverMemory(metaID: preview.id) {
            let remembered = rankedStreams.filter { ranked in
                ranked.stream.isPlayable
                    && StreamRanker.signature(
                        addonName: ranked.addonName,
                        info: ranked.info) == memory.signature
                    && StreamRanker.passesAutoFilters(
                        info: ranked.info, settings: store.settings)
            }.max { $0.score < $1.score }
            if let remembered { return remembered }
        }
        return StreamRanker.best(groups: streamGroups,
                                 settings: store.settings)
    }

    private func runSpeedTest() {
        guard let candidate = bestStream
                ?? StreamRanker.bestIgnoringFilters(
                    groups: streamGroups, settings: store.settings),
              let urlString = candidate.stream.url,
              let url = URL(string: urlString) else {
            speedTestText = store.tr(
                "ما في رابط مباشر نقيس عليه. القياس يتم بسحب عيّنة من رابط تشغيل عندك، بدون أي خدمة خارجية.",
                "No direct stream to measure. The test samples a stream URL you already have; no external service.")
            return
        }
        speedTesting = true
        speedTestText = store.tr(
            "جارٍ سحب عيّنة صغيرة من الرابط لقياس السرعة الفعلية…",
            "Sampling the stream to measure real throughput…")
        Task {
            let result = await NetworkSpeedTester.measure(
                url: url, headers: candidate.stream.requestHeaders)
            speedTesting = false
            if let result {
                speedTestText = store.tr(
                    "السرعة المقاسة من هذا الرابط: \(String(format: "%.0f", result.mbps)) Mbps (عيّنة \(result.bytesSampled / 1_000_000) MB خلال \(String(format: "%.1f", result.seconds)) ثانية). \(result.recommendationArabic)",
                    "Measured from this stream: \(String(format: "%.0f", result.mbps)) Mbps. \(result.recommendationArabic)")
            } else {
                speedTestText = store.tr(
                    "ما قدرنا نقيس من هذا الرابط (قد يرفض طلبات العيّنة). جرّب رابطًا آخر.",
                    "Could not measure from this stream (it may reject sample requests). Try another stream.")
            }
        }
    }

    private var meta: MetaPreview { detail?.asPreview ?? preview }
    private var videos: [MetaVideo] { detail?.videos ?? [] }
    private var isSeries: Bool { !videos.isEmpty }

    /// The video streams are requested for: selected episode, else the item itself.
    private var activeVideoID: String {
        selectedVideoID ?? videos.first?.id ?? preview.id
    }

    /// Episode after the active one, for تخطي النهاية والحلقة التالية.
    private var nextVideo: MetaVideo? {
        guard let index = videos.firstIndex(
            where: { $0.id == activeVideoID }),
              index + 1 < videos.count else { return nil }
        return videos[index + 1]
    }

    /// Outro skip → next episode: close the player, select the next
    /// episode, and auto-play its best stream once loaded.
    private func advanceToNextEpisode() {
        guard let next = nextVideo else { return }
        pendingAutoPlayNext = true
        playback = nil
        selectedVideoID = next.id
        if let season = next.season { selectedSeason = season }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 40) {
                    header
                    actions(proxy)
                    personalRatingRow
                    if isSeries { episodesSection }
                    castSection
                    similarSection
                    streamsSection
                        .id("streams")
                }
                .padding(.horizontal, 60)
                .padding(.vertical, 40)
            }
            .focusSection()
        }
        .background(store.palette.background.ignoresSafeArea())
        .fullScreenCover(item: $playback) { request in
            PlayerView(request: request,
                       onSkipToNextEpisode: nextVideo == nil
                           ? nil : { advanceToNextEpisode() })
                .environmentObject(store)
        }
        .sheet(isPresented: $showComparison) {
            ServerComparisonView(
                streams: displayedStreams,
                arabicSubtitles: arabicSubtitles) { ranked in
                showComparison = false
                playStream(ranked.stream, addonName: ranked.addonName)
            }
            .environmentObject(store)
        }
        .task {
            // Automatic Trakt pull when opening a title (debounced).
            await store.trakt.pullSync()
        }
        .onAppear {
            if !sortOrderLoaded {
                sortOrderLoaded = true
                sortOrder = store.settings.streamSortOrder
            }
            if !subtitleChoiceLoaded {
                subtitleChoiceLoaded = true
                selectedSubtitleURL = store
                    .serverMemory(metaID: preview.id)?.subtitleURL
            }
        }
        .onDisappear { stopTrailerPreview() }
        .onChange(of: playback) { _, newValue in
            if newValue != nil { stopTrailerPreview() }
        }
        .task { await loadDetail() }
        .task(id: activeVideoID) { await loadStreams() }
    }

    // MARK: Header (layout follows customization)

    @ViewBuilder
    private var header: some View {
        switch store.settings.detailLayout {
        case .backdropFirst:
            // Backdrop fills the header; title/meta/ratings/synopsis
            // sit over it on a gradient scrim (reference layout).
            ZStack(alignment: .bottomLeading) {
                PosterImage(urlString: meta.background ?? meta.poster,
                            title: meta.name, kind: .backdrop)
                    .frame(height: 780)
                if trailerPreviewActive, let trailer = directTrailer,
                   let url = trailer.url.flatMap(URL.init(string:)) {
                    TrailerPreviewView(url: url,
                                       headers: trailer.requestHeaders)
                        .frame(height: 780)
                        .transition(.opacity)
                }
                LinearGradient(
                    colors: [.clear,
                             store.palette.background.opacity(0.55),
                             store.palette.background.opacity(0.96)],
                    startPoint: .top, endPoint: .bottom)
                titleBlock(onBackdrop: true)
                    .padding(48)
            }
            .cornerRadius(24)
        case .posterFirst:
            HStack(alignment: .top, spacing: 48) {
                PosterImage(urlString: meta.poster, title: meta.name)
                    .frame(width: 380, height: 570)
                    .cornerRadius(24)
                titleBlock(onBackdrop: false)
            }
        }
    }

    private func titleBlock(onBackdrop: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(meta.name)
                .font(.system(size: 72, weight: .bold,
                              design: store.settings.fontChoice.design))
                .foregroundColor(onBackdrop
                                 ? .white
                                 : store.palette.primaryText)

            // genres/classification • duration • production year(s)
            HStack(spacing: 16) {
                if let genres = meta.genres, !genres.isEmpty {
                    Text(genres.joined(separator: "، "))
                }
                if let certification = meta.certification {
                    Text("• " + certification)
                }
                if let runtime = meta.runtime {
                    Text("• " + runtime)
                }
                if let year = meta.displayYear {
                    Text("• " + year)
                }
            }
            .font(.system(size: 28, weight: .medium))
            .foregroundColor(onBackdrop
                             ? Color.white.opacity(0.9)
                             : store.palette.secondaryText)

            if !ratings.isEmpty {
                // Ratings row ABOVE the synopsis (فوق القصة).
                HStack(spacing: 18) {
                    ForEach(ratings) { rating in
                        HStack(spacing: 10) {
                            Image(systemName: rating.source.symbol)
                                .foregroundColor(store.palette.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rating.display)
                                    .font(.system(size: 30,
                                                  weight: .bold))
                                    .foregroundColor(
                                        store.palette.primaryText)
                                Text(rating.source.label)
                                    .font(.system(size: 20))
                                    .foregroundColor(
                                        store.palette.secondaryText)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(store.palette.surface)
                        .cornerRadius(16)
                    }
                }
            }

            if let description = meta.description {
                Text(description)
                    .font(.system(size: 28))
                    .foregroundColor(onBackdrop
                                     ? Color.white.opacity(0.92)
                                     : store.palette.primaryText
                                        .opacity(0.9))
                    .frame(maxWidth: 1300, alignment: .leading)
            }

            if let cast = detail?.cast?.values, !cast.isEmpty {
                Text(store.tr("بطولة: ", "Cast: ") + cast.prefix(6).joined(separator: "، "))
                    .font(.system(size: 24))
                    .foregroundColor(store.palette.secondaryText)
            }
        }
    }

    private func actions(_ proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 16) {
        HStack(spacing: 28) {
            // تشغيل — smart one-click play (best stream + badges).
            Button {
                if let best = bestStream {
                    playStream(best.stream, addonName: best.addonName)
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Label(
                        store.settings.playerPreference
                            == .externalInfuse
                            ? store.tr("تشغيل في Infuse",
                                       "Play in Infuse")
                            : store.tr("تشغيل", "Play"),
                        systemImage: "play.fill")
                        .font(.system(size: 32, weight: .bold))
                    if let best = bestStream {
                        badgeRow(best.info.badges)
                    } else if isLoadingStreams {
                        Text(store.tr("جارٍ جلب الروابط…",
                                      "Loading streams…"))
                            .font(.system(size: 22))
                    }
                }
                .foregroundColor(.white)
                .padding(.horizontal, 36)
                .padding(.vertical, 20)
                .background(store.palette.accent.opacity(0.9))
                .cornerRadius(20)
            }
            .buttonStyle(.plain)
            .disabled(bestStream == nil)

            // اختيار السيرفر — jump to the stream/server list.
            Button {
                withAnimation {
                    proxy.scrollTo("streams", anchor: .top)
                }
            } label: {
                Label(store.tr("اختيار السيرفر", "Choose Server"),
                      systemImage: "server.rack")
            }

            Button {
                store.toggleMyList(MediaCollection.Item(
                    metaID: preview.id, type: preview.type,
                    name: meta.name, poster: meta.poster,
                    year: meta.year?.value,
                    rating: meta.imdbRating?.value,
                    background: meta.background,
                    overview: meta.description,
                    genres: meta.genres,
                    runtimeMinutes: parsedRuntimeMinutes))
            } label: {
                Label(
                    store.isInMyList(metaID: preview.id)
                        ? store.tr("في قائمتي", "In My List")
                        : store.tr("إضافة للقائمة", "Add to List"),
                    systemImage: store.isInMyList(metaID: preview.id)
                        ? "checkmark" : "plus")
            }

            if hasTrailer {
                trailerTile
            }

            Button {
                let watched = store.isWatched(videoID: activeVideoID)
                store.setWatched(videoID: activeVideoID, watched: !watched,
                                 metaID: preview.id, type: preview.type)
            } label: {
                Label(
                    store.isWatched(videoID: activeVideoID)
                        ? store.tr("شفته", "Watched")
                        : store.tr("علّم كمشاهَد", "Mark Watched"),
                    systemImage: "eye")
            }

            // Arabic subtitle availability (checked before playback;
            // negative is "unconfirmed", never a hard no).
            Label(
                arabicSubtitles == true
                    ? store.tr("ترجمة عربية متوفرة",
                               "Arabic subtitles available")
                    : arabicSubtitles == false
                        ? store.tr("الترجمة العربية غير مؤكدة",
                                   "Arabic subtitles unconfirmed")
                        : store.tr("جارٍ فحص الترجمة العربية…",
                                   "Checking Arabic subtitles…"),
                systemImage: arabicSubtitles == true
                    ? "captions.bubble.fill" : "captions.bubble")
                .foregroundColor(arabicSubtitles == true
                                 ? store.palette.accent
                                 : store.palette.secondaryText)
            if !subtitles.isEmpty {
                Text(store.tr("ترجمات متاحة: \(subtitles.count)",
                              "Subtitles available: \(subtitles.count)"))
                    .foregroundColor(store.palette.secondaryText)
            }
        }
        .font(.system(size: 28))
        if let trailerNote {
            Text(trailerNote)
                .font(.system(size: 24))
                .foregroundColor(store.palette.secondaryText)
        }
        }
    }

    /// Camera-shaped trailer tile: focus (debounced ~600ms) starts a
    /// muted inline preview in the backdrop; select plays fullscreen
    /// with sound. YouTube-only trailers cannot play in-app — the
    /// tile says so honestly instead of faking playback.
    private var trailerTile: some View {
        Button {
            stopTrailerPreview()
            if let trailer = directTrailer {
                playback = PlaybackRequest(
                    stream: trailer,
                    title: meta.name + store.tr(" — الإعلان",
                                                " — Trailer"),
                    type: preview.type,
                    videoID: preview.id + "-trailer",
                    metaID: preview.id, poster: meta.poster,
                    isTrailer: true)
            } else {
                trailerNote = store.tr(
                    "إعلان هذا العمل متوفر على يوتيوب فقط من الإضافة، وما يقدر يشتغل داخل ومضة مباشرة. افتح تطبيق يوتيوب على Apple TV وابحث عن إعلان «\(meta.name)».",
                    "This trailer is YouTube-only from the add-on and can't play inside Wamda. Open the YouTube app on Apple TV and search for the \(meta.name) trailer.")
            }
        } label: {
            VStack(spacing: 8) {
                Image(systemName: "video.fill")
                    .font(.system(size: 40))
                Text(store.tr("الإعلان", "Trailer"))
                    .font(.system(size: 24, weight: .semibold))
            }
            .frame(width: 170, height: 120)
            .background(store.palette.surface)
            .cornerRadius(20)
            .overlay(
                RoundedRectangle(cornerRadius: 20)
                    .stroke(trailerTileFocused
                            ? store.palette.accent : .clear,
                            lineWidth: 4))
        }
        .buttonStyle(.plain)
        .focused($trailerTileFocused)
        .onChange(of: trailerTileFocused) { _, focused in
            trailerFocusTask?.cancel()
            if focused {
                guard store.settings.trailerAutoplayOnFocus,
                      directTrailer != nil else { return }
                trailerFocusTask = Task {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard !Task.isCancelled, trailerTileFocused
                    else { return }
                    withAnimation { trailerPreviewActive = true }
                }
            } else {
                stopTrailerPreview()
            }
        }
    }

    private func stopTrailerPreview() {
        trailerFocusTask?.cancel()
        trailerFocusTask = nil
        if trailerPreviewActive {
            withAnimation { trailerPreviewActive = false }
        }
    }

    // MARK: Episodes

    private var seasons: [Int] {
        Array(Set(videos.map { $0.season ?? 1 })).sorted()
    }

    private var activeSeason: Int {
        selectedSeason ?? seasons.first ?? 1
    }

    private var seasonVideos: [MetaVideo] {
        videos.filter { ($0.season ?? 1) == activeSeason }
    }

    private var episodesSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Seasons selector chips (الموسم 1، الموسم 2…)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 18) {
                    ForEach(seasons, id: \.self) { season in
                        Button {
                            selectedSeason = season
                            if let first = videos.first(where: {
                                ($0.season ?? 1) == season }) {
                                selectedVideoID = first.id
                            }
                        } label: {
                            Text(store.tr("الموسم \(season)",
                                          "Season \(season)"))
                                .font(.system(size: 28,
                                              weight: .semibold))
                                .foregroundColor(
                                    season == activeSeason
                                        ? .black
                                        : store.palette.primaryText)
                                .padding(.horizontal, 34)
                                .padding(.vertical, 16)
                                .background(
                                    season == activeSeason
                                        ? store.palette.accent
                                        : store.palette.surface)
                                .cornerRadius(999)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 8)
            }
            .focusSection()

            // Horizontal landscape episode cards (reference layout).
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 32) {
                    ForEach(seasonVideos) { video in
                        episodeCard(video)
                    }
                }
                .padding(.vertical, 12)
            }
            .focusSection()
        }
    }

    private func episodeCard(_ video: MetaVideo) -> some View {
        let watched = store.isWatched(videoID: video.id)
        let hideDetails = store.settings.hideSpoilers && !watched
        let progress = store.activeProfile.progress[video.id] ?? 0
        let isSelected = selectedVideoID == video.id
            || (selectedVideoID == nil && video.id == videos.first?.id)
        return Button {
            selectedVideoID = video.id
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                ZStack(alignment: .bottomLeading) {
                    PosterImage(
                        urlString: hideDetails
                            ? nil : video.thumbnail,
                        title: "")
                        .frame(width: 540, height: 304)
                    if watched {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 40))
                            .foregroundColor(store.palette.accent)
                            .padding(16)
                    }
                    if progress > 0 && progress < 0.95 {
                        ProgressView(value: progress)
                            .tint(store.palette.accent)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                    }
                }
                .cornerRadius(18)
                .overlay(
                    RoundedRectangle(cornerRadius: 18)
                        .stroke(isSelected
                                ? store.palette.accent : .clear,
                                lineWidth: 4))

                Text(hideDetails
                     ? "\(video.episodeNumber ?? 0). "
                        + store.tr("حلقة لم تشاهدها بعد",
                                   "Unwatched episode")
                     : "\(video.episodeNumber ?? 0). "
                        + video.displayTitle)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundColor(store.palette.primaryText)
                    .lineLimit(1)
                if let detail,
                   let finale = DiscoveryService.finaleBadge(
                       video: video, detail: detail) {
                    Text(finale)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 5)
                        .background(store.palette.accent)
                        .cornerRadius(8)
                }
                if let released = video.released {
                    Text(airDateText(released))
                        .font(.system(size: 24))
                        .foregroundColor(store.palette.secondaryText)
                }
                if !hideDetails,
                   let overview = video.overview ?? video.description {
                    Text(overview)
                        .font(.system(size: 24))
                        .foregroundColor(store.palette.secondaryText)
                        .lineLimit(2)
                        .frame(width: 540, alignment: .leading)
                }
            }
            .frame(width: 540, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func airDateText(_ released: String) -> String {
        let parser = ISO8601DateFormatter()
        let dayParser = DateFormatter()
        dayParser.dateFormat = "yyyy-MM-dd"
        dayParser.locale = Locale(identifier: "en_US_POSIX")
        let date = parser.date(from: released)
            ?? dayParser.date(from: String(released.prefix(10)))
        guard let date else { return released }
        let formatter = DateFormatter()
        formatter.locale = Locale(
            identifier: store.settings.language == .arabic
                ? "ar" : "en")
        formatter.dateStyle = .medium
        return formatter.string(from: date)
    }

    private func episodeLabel(_ video: MetaVideo) -> String {
        if let season = video.season, let episode = video.episodeNumber {
            return "S\(season) E\(episode)"
        }
        if let episode = video.episodeNumber {
            return store.tr("حلقة \(episode)", "Episode \(episode)")
        }
        return video.id
    }


    // MARK: Personal rating / cast / similar

    private var personalRatingRow: some View {
        HStack(spacing: 20) {
            Text(store.tr("تقييمي", "My Rating"))
                .font(.system(size: 30, weight: .bold))
                .foregroundColor(store.palette.primaryText)
            ForEach(1...5, id: \.self) { star in
                Button {
                    let current = store.personalRating(
                        metaID: preview.id)
                    store.setPersonalRating(
                        metaID: preview.id, type: preview.type,
                        stars: current == star ? nil : star)
                } label: {
                    Image(systemName:
                        (store.personalRating(metaID: preview.id) ?? 0)
                            >= star ? "star.fill" : "star")
                        .font(.system(size: 40))
                        .foregroundColor(store.palette.accent)
                }
                .buttonStyle(.plain)
            }
            Text(store.isGuestMode
                 ? store.tr("وضع الضيف: التقييم ما ينحفظ",
                            "Guest mode: rating is not saved")
                 : store.trakt.isConnected
                    ? store.tr("ينزامن مع Trakt تلقائيًا",
                               "Syncs to Trakt automatically")
                    : store.tr("تقييمك الشخصي، منفصل عن تقييمات الجمهور",
                               "Your personal rating, separate from community scores"))
                .font(.system(size: 23))
                .foregroundColor(store.palette.secondaryText)
            Spacer()
        }
    }

    @ViewBuilder
    private var castSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(store.tr("طاقم العمل", "Cast & Crew"))
                .font(.system(size: 38, weight: .bold))
                .foregroundColor(store.palette.primaryText)
            if !castLoaded {
                ProgressView()
            } else if castMembers.isEmpty {
                Text(store.tr(
                    "الإضافة ما وفّرت طاقم عمل لهذا العنوان. الصور والأدوار تظهر إذا حفظت توكن TMDB في قسم المزامنة وكان للعنوان معرّف IMDb/TMDB.",
                    "The add-on provided no cast for this title. Photos and roles appear with a TMDB token saved in Sync and an IMDb/TMDB id."))
                    .font(.system(size: 25))
                    .foregroundColor(store.palette.secondaryText)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 30) {
                        ForEach(castMembers) { person in
                            NavigationLink(value: PersonRef(
                                name: person.name,
                                tmdbPersonID: person.tmdbPersonID,
                                photoURL: person.photoURL)) {
                                VStack(spacing: 12) {
                                    PosterImage(
                                        urlString: person.photoURL,
                                        title: person.name)
                                        .frame(width: 220, height: 300)
                                        .cornerRadius(18)
                                    Text(person.name)
                                        .font(.system(size: 26,
                                                      weight: .semibold))
                                        .foregroundColor(
                                            store.palette.primaryText)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                    if let role = person.role,
                                       !role.isEmpty {
                                        Text(person.isDirector
                                             ? store.tr("إخراج", "Director")
                                             : role)
                                            .font(.system(size: 22))
                                            .foregroundColor(
                                                store.palette.secondaryText)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.center)
                                    }
                                }
                                .frame(width: 230)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 10)
                }
                .focusSection()
            }
        }
    }

    @ViewBuilder
    private var similarSection: some View {
        if similarLoaded, !similarTitles.isEmpty {
            PosterRow(
                title: store.tr("قد يعجبك أيضًا", "You May Also Like"),
                items: similarTitles)
                .padding(.horizontal, -60)
        } else if similarLoaded {
            VStack(alignment: .leading, spacing: 12) {
                Text(store.tr("قد يعجبك أيضًا", "You May Also Like"))
                    .font(.system(size: 38, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                Text(store.tr(
                    "ما لقينا عناوين مشابهة من إضافاتك لهذا العمل.",
                    "No similar titles found from your add-ons for this title."))
                    .font(.system(size: 25))
                    .foregroundColor(store.palette.secondaryText)
            }
        }
    }

    // MARK: Streams

    private var streamsSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(store.tr("روابط المشاهدة من إضافاتك", "Streams from your add-ons"))
                .font(.system(size: 38, weight: .bold))
                .foregroundColor(store.palette.primaryText)

            if let externalPlayerMessage {
                Text(externalPlayerMessage)
                    .font(.system(size: 26))
                    .foregroundColor(store.palette.accent)
            }

            if store.enabledAddons.isEmpty {
                Text(store.tr("لا توجد إضافات مثبتة بعد.",
                              "No add-ons installed yet."))
                    .foregroundColor(store.palette.secondaryText)
            } else if isLoadingStreams {
                ProgressView()
            } else if streamGroups.isEmpty {
                Text(store.tr("إضافاتك ما رجّعت روابط لهذا العنوان.",
                              "Your add-ons returned no streams for this title."))
                    .foregroundColor(store.palette.secondaryText)
            } else {
                smartPlayButton
                if bestStream == nil,
                   StreamRanker.bestIgnoringFilters(
                       groups: streamGroups,
                       settings: store.settings) != nil {
                    Text(store.tr(
                        "ما في رابط يطابق فلاتر التشغيل التلقائي عندك (الجودة/الحجم/استبعاد الجودة الرديئة). عدّلها من الإعدادات أو اختر يدويًا من القائمة تحت.",
                        "No stream matches your auto-play filters (quality/size/low-quality exclusion). Adjust them in Settings or pick manually below."))
                        .font(.system(size: 25))
                        .foregroundColor(store.palette.accent)
                }
                HStack(spacing: 24) {
                    Button {
                        showComparison = true
                    } label: {
                        Label(store.tr("مقارنة السيرفرات",
                                       "Compare Servers"),
                              systemImage: "tablecells")
                    }
                    subtitleFilePicker
                    Button {
                        runSpeedTest()
                    } label: {
                        Label(speedTesting
                              ? store.tr("جارٍ القياس…", "Measuring…")
                              : store.tr("قياس سرعة هذا الرابط",
                                         "Test This Stream's Speed"),
                              systemImage: "speedometer")
                    }
                    .disabled(speedTesting)
                }
                .font(.system(size: 26))
                if let speedTestText {
                    Text(speedTestText)
                        .font(.system(size: 25))
                        .foregroundColor(store.palette.secondaryText)
                        .frame(maxWidth: 1500, alignment: .leading)
                }
                streamControls
                if displayedStreams.isEmpty {
                    Text(store.tr(
                        "ما في روابط تطابق الفلترة الحالية.",
                        "No streams match the current filters."))
                        .foregroundColor(store.palette.secondaryText)
                } else {
                    // Origin-style: streams grouped under their add-on,
                    // ranked inside each group by the chosen sort.
                    ForEach(streamGroups.indices, id: \.self) { groupIndex in
                        let group = streamGroups[groupIndex]
                        let groupStreams = displayedStreams.filter {
                            $0.addonName == group.addon.manifest.name
                        }
                        if !groupStreams.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(spacing: 14) {
                                Image(systemName:
                                    "puzzlepiece.extension.fill")
                                    .foregroundColor(
                                        store.palette.accent)
                                Text(group.addon.manifest.name)
                                    .font(.system(size: 30,
                                                  weight: .bold))
                                    .foregroundColor(
                                        store.palette.primaryText)
                                Text("\(groupStreams.count)")
                                    .font(.system(size: 24,
                                                  weight: .semibold))
                                    .foregroundColor(
                                        store.palette.secondaryText)
                            }
                            ForEach(groupStreams) { ranked in
                                streamRow(ranked)
                            }
                        }
                        }
                    }
                }
            }
        }
    }


    /// اختيار ملف الترجمة beside server selection: external files
    /// from add-ons (language · format · source) or automatic
    /// preferred-language sync. Embedded tracks are selectable in
    /// the player. The choice is remembered per title.
    private var subtitleFilePicker: some View {
        Menu {
            Button {
                selectedSubtitleURL = nil
                store.rememberSubtitleChoice(
                    metaID: preview.id, subtitle: nil)
            } label: {
                Label(store.tr("تلقائي (اللغة المفضلة)",
                               "Automatic (preferred language)"),
                      systemImage: selectedSubtitleURL == nil
                          ? "checkmark.circle.fill" : "circle")
            }
            ForEach(subtitles, id: \.url) { subtitle in
                Button {
                    selectedSubtitleURL = subtitle.url
                    store.rememberSubtitleChoice(
                        metaID: preview.id, subtitle: subtitle)
                } label: {
                    Label(subtitle.pickerLabel,
                          systemImage: selectedSubtitleURL == subtitle.url
                              ? "checkmark.circle.fill" : "captions.bubble")
                }
            }
            if subtitles.isEmpty {
                Text(store.tr(
                    "لا ملفات ترجمة خارجية من الإضافات — المدمجة تُختار من المشغّل",
                    "No external subtitle files from add-ons — embedded tracks are picked in the player"))
            }
        } label: {
            Label(chosenSubtitleLabel,
                  systemImage: "captions.bubble.fill")
        }
    }

    private var chosenSubtitleLabel: String {
        if let selectedSubtitleURL,
           let chosen = subtitles.first(
               where: { $0.url == selectedSubtitleURL }) {
            return store.tr("الترجمة: \(chosen.pickerLabel)",
                            "Subtitles: \(chosen.pickerLabel)")
        }
        return store.tr("اختيار ملف الترجمة", "Choose Subtitle File")
    }

    private var chosenSubtitle: AddonSubtitle? {
        if let selectedSubtitleURL {
            return subtitles.first { $0.url == selectedSubtitleURL }
        }
        return nil
    }

    /// One-click smart play: picks the best stream per the ranking
    /// preferences and shows why (badges). Respects the chosen
    /// player, including external Infuse.
    @ViewBuilder
    private var smartPlayButton: some View {
        if let best = bestStream {
            Button {
                playStream(best.stream)
            } label: {
                HStack(spacing: 24) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 64))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(store.settings.playerPreference == .externalInfuse
                             ? store.tr("تشغيل ذكي في Infuse",
                                        "Smart Play in Infuse")
                             : store.tr("تشغيل ذكي", "Smart Play"))
                            .font(.system(size: 36, weight: .bold))
                        Text(store.tr(
                            "أفضل رابط حسب تفضيلاتك من \(best.addonName)",
                            "Best stream for your preferences, from \(best.addonName)"))
                            .font(.system(size: 24))
                            .foregroundColor(.white.opacity(0.85))
                        badgeRow(best.info.badges)
                    }
                    Spacer()
                }
                .foregroundColor(.white)
                .padding(28)
                .background(store.palette.accent.opacity(0.85))
                .cornerRadius(20)
            }
            .buttonStyle(.plain)
        }
    }

    private func badgeRow(_ badges: [String]) -> some View {
        HStack(spacing: 10) {
            ForEach(badges, id: \.self) { badge in
                Text(badge)
                    .font(.system(size: 21, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.45))
                    .cornerRadius(8)
            }
        }
    }

    private var streamControls: some View {
        HStack(spacing: 28) {
            Picker(store.tr("الترتيب", "Sort"), selection: $sortOrder) {
                Text(store.tr("الأذكى", "Smart")).tag(StreamSortOrder.smart)
                Text(store.tr("الجودة", "Quality"))
                    .tag(StreamSortOrder.quality)
                Text(store.tr("الحجم", "Size")).tag(StreamSortOrder.size)
                Text(store.tr("حسب الإضافة", "By Add-on"))
                    .tag(StreamSortOrder.addonOrder)
            }
            .frame(width: 560)
            Picker(store.tr("فلتر الجودة", "Quality Filter"),
                   selection: $qualityFilter) {
                Text(store.tr("الكل", "All")).tag(Int?.none)
                Text("4K").tag(Int?.some(4))
                Text("1080p").tag(Int?.some(3))
                Text("720p").tag(Int?.some(2))
            }
            .frame(width: 500)
            Picker("HDR", selection: $hdrFilter) {
                Text(store.tr("الكل", "All")).tag(HDRKind?.none)
                Text("Dolby Vision").tag(HDRKind?.some(.dolbyVision))
                Text("HDR10").tag(HDRKind?.some(.hdr10))
                Text("HDR10+").tag(HDRKind?.some(.hdr10Plus))
            }
            .frame(width: 520)
            Spacer()
        }
        .font(.system(size: 26))
    }

    private func playStream(_ stream: AddonStream,
                            addonName: String? = nil) {
        guard stream.isPlayable else { return }
        // ذاكرة السيرفر: remember signature + subtitle choice.
        if let addonName {
            store.rememberServer(
                metaID: preview.id, addonName: addonName,
                info: StreamParser.parse(stream),
                subtitleLanguage:
                    store.settings.preferredSubtitleLanguage)
        }
        if store.settings.playerPreference == .externalInfuse {
            Task { await playInInfuse(stream) }
        } else {
            Task {
                await store.trakt.pullSync(force: true)
                let canonicalID = TraktIdentity.parse(
                    videoID: activeVideoID, metaID: preview.id,
                    type: preview.type)?.localVideoID
                let fraction = store.activeProfile
                    .progress[activeVideoID]
                    ?? canonicalID.flatMap {
                        store.activeProfile.progress[$0] }
                let resume = (fraction ?? 0) > 0
                    ? (fraction ?? 0)
                        * Double(parsedRuntimeMinutes ?? 0) * 60
                    : 0
                playback = PlaybackRequest(
                    stream: stream,
                    title: meta.name,
                    type: preview.type,
                    videoID: activeVideoID,
                    metaID: preview.id,
                    poster: meta.poster,
                    resumeSeconds: resume,
                    subtitles: subtitles,
                    genres: meta.genres ?? [],
                    hasNextEpisode: nextVideo != nil,
                    preferredSubtitleURL: chosenSubtitle?.url
                        ?? selectedSubtitleURL,
                    preferredSubtitleTrackName: chosenSubtitle?.trackName)
            }
        }
    }

    private func streamRow(_ ranked: RankedStream) -> some View {
        let stream = ranked.stream
        return HStack(spacing: 20) {
        Button {
            playStream(stream, addonName: ranked.addonName)
        } label: {
            HStack(spacing: 20) {
                Image(systemName: stream.isPlayable ? "play.fill" : "play.slash")
                    .foregroundColor(stream.isPlayable
                                     ? store.palette.accent
                                     : store.palette.secondaryText)
                VStack(alignment: .leading, spacing: 4) {
                    Text(stream.displayName)
                        .font(.system(size: 28))
                        .foregroundColor(store.palette.primaryText)
                        .lineLimit(2)
                    if let description = stream.description, !description.isEmpty {
                        Text(description)
                            .font(.system(size: 22))
                            .foregroundColor(store.palette.secondaryText)
                            .lineLimit(2)
                    }
                    if !ranked.info.badges.isEmpty {
                        badgeRow(ranked.info.badges)
                    }
                    if !stream.isPlayable {
                        Text(store.tr("رابط غير مباشر — غير قابل للتشغيل في ومضة",
                                      "No direct URL — not playable in Wamda"))
                            .font(.system(size: 22))
                            .foregroundColor(store.palette.secondaryText)
                    }
                }
                Spacer()
                if store.settings.showQualityBadge,
                   let quality = qualityHint(stream) {
                    Text(quality)
                        .font(.system(size: 22, weight: .bold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(store.palette.accent.opacity(0.25))
                        .cornerRadius(8)
                }
            }
            .padding(22)
            .background(store.palette.surface)
            .cornerRadius(16)
        }
        .disabled(!stream.isPlayable)

        // Per-stream external player action, available regardless of the
        // default player preference.
        Button {
            Task { await playInInfuse(stream) }
        } label: {
            VStack(spacing: 8) {
                Image(systemName: "arrow.up.forward.app.fill")
                    .font(.system(size: 32))
                Text(store.tr("تشغيل في Infuse", "Play in Infuse"))
                    .font(.system(size: 22, weight: .semibold))
                    .multilineTextAlignment(.center)
            }
            .foregroundColor(store.palette.accent)
            .frame(width: 200)
            .padding(.vertical, 22)
            .background(store.palette.surface)
            .cornerRadius(16)
        }
        .disabled(!stream.isPlayable)
        }
    }

    /// Sends one stream to Infuse via its x-callback-url API. First
    /// pulls the latest Trakt playback (so a position saved by Infuse
    /// itself, or another device, wins), then derives the resume
    /// position from stored progress × runtime when both are known.
    /// Filename comes from the stream title; the first subtitle
    /// matching the preferred language (else the first) is passed.
    /// Proxy headers cannot be passed — warned about when present.
    /// On return (wamda://success) AppStore pulls Trakt again so
    /// Wamda reflects what Infuse scrobbled.
    private func playInInfuse(_ stream: AddonStream) async {
        guard stream.isPlayable, let streamURL = stream.url else { return }
        guard ExternalPlayerService.isInfuseAvailable else {
            externalPlayerMessage = store.tr(
                "Infuse غير مثبّت على هذا الجهاز. ثبّته من App Store (إصدار 8.4.7 أو أحدث) أو شغّل الرابط بمشغّل ومضة الداخلي.",
                "Infuse is not installed on this device. Install it from the App Store (8.4.7 or later), or play this stream with Wamda's built-in player.")
            return
        }

        await store.trakt.pullSync(force: true)

        // Trakt may store progress under the canonical IMDb/TMDB id
        // even when the add-on video id differs slightly; check both.
        let canonicalID = TraktIdentity.parse(
            videoID: activeVideoID, metaID: preview.id,
            type: preview.type)?.localVideoID
        let fraction = store.activeProfile.progress[activeVideoID]
            ?? canonicalID.flatMap { store.activeProfile.progress[$0] }
        var positionSeconds: Int?
        if let fraction, fraction > 0,
           let runtimeMinutes = parsedRuntimeMinutes {
            positionSeconds = Int(fraction * Double(runtimeMinutes) * 60)
        }

        let filename = [stream.title, stream.name]
            .compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            ?? meta.name

        let preferred = store.settings.preferredSubtitleLanguage
        let subtitle = subtitles.first {
            $0.lang.lowercased().hasPrefix(preferred.lowercased())
        } ?? subtitles.first

        let opened = await ExternalPlayerService.openInInfuse(
            streamURL: streamURL,
            positionSeconds: positionSeconds,
            filename: filename,
            subtitleURL: subtitle?.url)

        if !opened {
            externalPlayerMessage = store.tr(
                "ما قدرنا نفتح Infuse. تأكد إنه مثبّت ومحدّث، أو جرّب مشغّل ومضة الداخلي.",
                "Could not open Infuse. Make sure it is installed and up to date, or try Wamda's built-in player.")
        } else if !stream.requestHeaders.isEmpty {
            externalPlayerMessage = store.tr(
                "تنبيه: هذا الرابط يحتاج هيدرز خاصة ما تنتقل لـ Infuse، فممكن يفشل هناك. مشغّل ومضة الداخلي يدعمها.",
                "Note: this stream needs custom headers that cannot be passed to Infuse, so it may fail there. Wamda's built-in player supports them.")
        } else {
            externalPlayerMessage = nil
        }
    }

    /// Runtime in minutes parsed from meta text like "142 min" / "2h 22m".
    private var parsedRuntimeMinutes: Int? {
        guard let runtime = meta.runtime?.lowercased() else { return nil }
        let numbers = runtime
            .components(separatedBy: CharacterSet.decimalDigits.inverted)
            .compactMap { Int($0) }
        guard !numbers.isEmpty else { return nil }
        if runtime.contains("h"), numbers.count >= 2 {
            return numbers[0] * 60 + numbers[1]
        }
        if runtime.contains("h") {
            return numbers[0] * 60
        }
        return numbers[0]
    }

    private func qualityHint(_ stream: AddonStream) -> String? {
        let text = stream.displayName.lowercased()
        if text.contains("2160") || text.contains("4k") { return "4K" }
        if text.contains("1080") { return "1080p" }
        if text.contains("720") { return "720p" }
        if text.contains("480") { return "480p" }
        return nil
    }

    // MARK: Loading

    private func loadDetail() async {
        let client = AddonClient()
        // Prefer the add-on that produced this item; otherwise try any
        // add-on declaring the meta resource for this type/id.
        var candidates: [InstalledAddon] = []
        if let source = preview.sourceManifestURL,
           let addon = store.enabledAddons.first(where: { $0.manifestURL == source }) {
            candidates.append(addon)
        }
        for addon in store.enabledAddons
        where !candidates.contains(where: { $0.manifestURL == addon.manifestURL }) {
            if let resource = addon.manifest.resource(named: "meta"),
               resource.matches(type: preview.type, id: preview.id) {
                candidates.append(addon)
            }
        }
        for addon in candidates {
            if let loaded = try? await client.meta(
                addon: addon, type: preview.type, id: preview.id) {
                detail = loaded
                ratings = await RatingsService.ratings(
                    for: loaded, store: store)
                // Non-blocking discovery extras.
                Task {
                    castMembers = await DiscoveryService.cast(
                        for: loaded)
                    castLoaded = true
                }
                Task {
                    similarTitles = await DiscoveryService.similar(
                        for: loaded, store: store)
                    similarLoaded = true
                }
                return
            }
        }
    }

    private func loadStreams() async {
        guard !store.enabledAddons.isEmpty else { return }
        isLoadingStreams = true
        defer { isLoadingStreams = false }
        let client = AddonClient()
        streamGroups = await client.allStreams(
            addons: store.enabledAddons, type: preview.type, videoID: activeVideoID)
        subtitles = await client.allSubtitles(
            addons: store.enabledAddons, type: preview.type, videoID: activeVideoID)
        // Arabic availability from already-fetched subtitles first,
        // else cached add-on query (title + episode ids).
        if subtitles.contains(where: {
            DiscoveryService.isArabicLanguage($0.lang)
        }) {
            arabicSubtitles = true
        } else {
            var ids = [preview.id]
            if activeVideoID != preview.id { ids.append(activeVideoID) }
            arabicSubtitles = await DiscoveryService
                .arabicSubtitlesAvailable(
                    store: store, type: preview.type, videoIDs: ids)
        }
        if pendingAutoPlayNext {
            pendingAutoPlayNext = false
            if let best = bestStream {
                playStream(best.stream, addonName: best.addonName)
            }
        }
    }
}


/// Muted inline trailer preview (AVPlayerLayer), looped, no controls.
/// Created only while the camera tile holds focus (after debounce).
struct TrailerPreviewView: UIViewRepresentable {
    let url: URL
    let headers: [String: String]

    func makeUIView(context: Context) -> TrailerPreviewUIView {
        let view = TrailerPreviewUIView()
        view.start(url: url, headers: headers)
        return view
    }

    func updateUIView(_ view: TrailerPreviewUIView, context: Context) {}

    static func dismantleUIView(_ view: TrailerPreviewUIView,
                                coordinator: ()) {
        view.stop()
    }
}

final class TrailerPreviewUIView: UIView {
    private var player: AVPlayer?
    private var looper: AVPlayerLooper?

    override class var layerClass: AnyClass { AVPlayerLayer.self }

    func start(url: URL, headers: [String: String]) {
        let asset = AVURLAsset(
            url: url,
            options: headers.isEmpty ? nil : [
                "AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        let queue = AVQueuePlayer(playerItem: item)
        queue.isMuted = true
        looper = AVPlayerLooper(player: queue, templateItem: item)
        player = queue
        (layer as? AVPlayerLayer)?.player = queue
        (layer as? AVPlayerLayer)?.videoGravity = .resizeAspectFill
        queue.play()
    }

    func stop() {
        player?.pause()
        player = nil
        looper = nil
    }
}
