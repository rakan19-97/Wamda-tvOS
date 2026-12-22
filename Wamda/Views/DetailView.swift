import SwiftUI
import UIKit
import AVFoundation
import AVKit

/// Detail page: meta from the source add-on (falling back to the preview),
/// episodes for series, and streams aggregated across all enabled add-ons.
struct DetailView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let preview: MetaPreview

    @State private var detail: MetaDetail?
    @State private var streamGroups: [(addon: InstalledAddon, streams: [AddonStream])] = []
    @State private var subtitles: [AddonSubtitle] = []
    @State private var selectedVideoID: String?
    @State private var isLoadingStreams = false
    @State private var playback: PlaybackRequest?
    @State private var externalPlayerMessage: String?
    /// Debrid resolve progress/error (Arabic), shown by the
    /// actions and the stream list.
    @State private var debridStatus: String?
    @State private var debridResolving = false
    @State private var pendingUncachedHash: String?
    @State private var sortOrder: StreamSortOrder = .smart
    @State private var sortOrderLoaded = false
    @State private var qualityFilter: Int? = nil   // qualityRank
    @State private var hdrFilter: HDRKind? = nil
    @State private var ratings: [TitleRating] = []
    @State private var trailerPreviewActive = false
    @State private var trailerFocusTask: Task<Void, Never>?
    @State private var actionNote: String?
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
    /// Focus starts on Play so the remote lands on the primary
    /// action (previously nothing owned initial focus and the
    /// disabled Play button could not be reached at all).
    @FocusState private var focusedAction: DetailAction?
    /// Focus target inside the stream list (RankedStream.id, or
    /// "smart-play"). Source / episode-source presses move FOCUS
    /// here, not just scroll — scrolling alone left focus behind
    /// on the action row (audit item).
    @FocusState private var focusedStreamID: String?
    /// Source was pressed before streams arrived: focus the list
    /// as soon as loadStreams finishes.
    @State private var pendingStreamFocus = false
    @State private var didSetInitialFocus = false
    enum DetailAction: Hashable {
        case play, source, trailer, myList, like, dislike, watched
    }

    /// Persisted verdict (Profile.verdicts via AppStore.setVerdict);
    /// legacy star ratings migrate on read for old saves.
    private var verdict: PersonalVerdict? {
        if let stored = store.activeProfile.verdicts[preview.id] {
            return stored
        }
        if let stars = store.personalRating(metaID: preview.id) {
            return PersonalVerdict(stars: stars)
        }
        return nil
    }

    private func toggleVerdict(_ choice: PersonalVerdict) {
        let next: PersonalVerdict? = verdict == choice ? nil : choice
        store.setVerdict(metaID: preview.id, type: preview.type,
                         verdict: next)
    }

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
                StreamRanker.isAutoCandidate(
                    stream: ranked.stream, settings: store.settings)
                    && StreamRanker.signature(
                        addonName: ranked.addonName,
                        info: ranked.info) == memory.signature
                    && StreamRanker.passesAutoFilters(
                        info: ranked.info, settings: store.settings)
            }.max { $0.score < $1.score }
            if let remembered { return remembered }
            // Same quality/HDR as last time on this show (item 38):
            // next episode auto-selects the remembered quality even
            // when the exact server signature is gone. Signature is
            // addon|qualityLabel|remux|hdr|codec|audio.
            let parts = memory.signature
                .split(separator: "|", omittingEmptySubsequences: false)
                .map(String.init)
            if parts.count >= 4, !parts[1].isEmpty {
                let sameQuality = rankedStreams.filter { ranked in
                    StreamRanker.isAutoCandidate(
                        stream: ranked.stream, settings: store.settings)
                        && ranked.info.qualityLabel == parts[1]
                        && (parts[3].isEmpty
                            || ranked.info.hdr.rawValue == parts[3])
                        && StreamRanker.passesAutoFilters(
                            info: ranked.info, settings: store.settings)
                }.max { $0.score < $1.score }
                if let sameQuality { return sameQuality }
            }
        }
        return StreamRanker.best(groups: streamGroups,
                                 settings: store.settings)
    }

    /// Move focus into the stream list (smart-play card first,
    /// else first displayed stream). If streams have not arrived
    /// yet and `allowPending` is set, remember the intent and
    /// apply it in loadStreams; once loading has finished a
    /// missing target clears the intent instead of leaving a
    /// stale pending flag that would yank focus on a later
    /// episode load. Returns true when focus moved or the move
    /// was deferred, false when there is nowhere to land (the
    /// caller then explains in place and focus stays put, so
    /// the remote is never trapped or silently dropped).
    @discardableResult
    private func focusStreamList(allowPending: Bool = true)
        -> Bool {
        let focusable = displayedStreams.filter {
            $0.stream.isPlayable || $0.stream.isDebridResolvable
        }
        let target: String?
        if let best = bestStream,
           focusable.contains(where: { $0.id == best.id }) {
            target = best.id
        } else if let first = focusable.first {
            target = first.id
        } else if bestStream != nil {
            target = "smart-play"
        } else {
            target = nil
        }
        guard let target else {
            pendingStreamFocus = allowPending
            return allowPending
        }
        pendingStreamFocus = false
        // Let the scroll settle, then hand focus over; the focus
        // engine keeps the focused row on screen (scroll
        // follows focus into the list).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            focusedAction = nil
            focusedStreamID = target
        }
        return true
    }

    private static func containsArabic(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0x0600...0x06FF).contains($0.value)
        }
    }

    /// Synopsis choice (items 33/36): when the UI is Arabic and
    /// any candidate description is Arabic, prefer it over an
    /// English one from another add-on/preview.
    private var preferredDescription: String? {
        let candidates = [detail?.description, preview.description]
            .compactMap { $0 }
            .filter { !$0.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty }
        if store.settings.language == .arabic,
           let arabic = candidates.first(
               where: Self.containsArabic) {
            return arabic
        }
        return candidates.first
    }

    private func runSpeedTest() {
        guard !speedTesting else { return }
        // Direct streams only: a Debrid (infoHash) pick has no URL
        // to sample until resolved.
        guard let candidate = rankedStreams
                .filter({ $0.stream.isPlayable })
                .max(by: { $0.score < $1.score }),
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
        Task { @MainActor in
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

    /// Detail artwork defaults to maximum quality (TMDB original /
    /// largest CDN variant), decoded at display size. The Layout
    /// setting can turn this off to follow poster quality instead.
    private var detailQuality: PosterQuality? {
        store.settings.detailArtworkMaxQuality ? .uhd4k : nil
    }
    private var videos: [MetaVideo] { detail?.videos ?? [] }
    private var isSeries: Bool { !videos.isEmpty }

    /// The video streams are requested for: selected episode, else the item itself.
    private var activeVideoID: String {
        // Default episode = first of the default season (first
        // season >= 1; Season 0 specials only if nothing else),
        // matching what the episodes row shows selected.
        selectedVideoID ?? seasonVideos.first?.id
            ?? videos.first?.id ?? preview.id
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
                VStack(alignment: .leading,
                       spacing: WamdaMetrics.rowSpacing) {
                    header
                    actions(proxy)
                    if isSeries { episodesSection(proxy) }
                    similarSection
                    streamsSection
                        .id("streams")
                }
                // Shared tvOS margins, measured from the screen
                // edge (the scroll view ignores the safe area
                // below, so these are the true 90/60 insets and
                // are not stacked on top of the system inset).
                .padding(.horizontal, WamdaMetrics.sideMargin)
                .padding(.vertical, WamdaMetrics.verticalMargin)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Full-screen page over the full-screen backdrop;
            // content carries the 90/60 margins itself. Focus
            // starts on Play and the scroll view follows focus
            // in all four directions from there.
            .ignoresSafeArea()
            .focusSection()
            .defaultFocus($focusedAction, .play)
        }
        .background { detailBackdrop }
        // Menu/back pops exactly this page (never exits the app).
        .onExitCommand { dismiss() }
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
            // Land focus on Play once the hierarchy exists
            // (first appearance only, so returning from the
            // player does not yank focus back).
            if !didSetInitialFocus {
                didSetInitialFocus = true
                DispatchQueue.main.async { focusedAction = .play }
            }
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

    /// Detail artwork as a full-screen background (both layouts),
    /// scrimmed into the theme background so text stays readable.
    /// Hit-testing off: artwork/gradient/preview must never sit in
    /// the focus path or swallow remote presses.
    private var detailBackdrop: some View {
        ZStack {
            store.palette.background
            PosterImage(urlString: meta.background ?? meta.poster,
                        title: meta.name, kind: .backdrop,
                        fallbackURLString: meta.poster,
                        qualityOverride: detailQuality,
                        maxPixelSize: 3840)
                .ignoresSafeArea()
            if trailerPreviewActive, let trailer = directTrailer,
               let url = trailer.url.flatMap(URL.init(string:)) {
                TrailerPreviewView(url: url,
                                   headers: trailer.requestHeaders)
                    .ignoresSafeArea()
                    .transition(.opacity)
            }
            LinearGradient(
                colors: [store.palette.background.opacity(0.25),
                         store.palette.background.opacity(0.72),
                         store.palette.background],
                startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            LinearGradient(
                colors: [store.palette.background.opacity(0.55),
                         .clear],
                startPoint: .leading, endPoint: .center)
                .ignoresSafeArea()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    // MARK: Header (reference layout over full-screen backdrop)
    //
    // Rakan's reference (The Mentalist): full-screen backdrop,
    // poster card floating at the physical LEFT, right side has
    // the big title, one meta line (genres • duration • years •
    // IMDb), a country/awards-style line when data exists (the
    // add-on model carries director/status/certification, so
    // those show here — country/awards are not in the model),
    // Arabic synopsis, circular cast headshots + names, then the
    // icon action row below, season chips, episode cards.
    // Other linked ratings sit as Origin-style boxes near the
    // meta line. No nav bar is hardcoded here — the top bar in
    // the reference is the user's optional navigation style.
    // Both detailLayout settings use this layout now;
    // posterFirst only enlarges the floating poster.

    private var header: some View {
        // Reference poster is 340x510; the poster-first layout
        // setting only enlarges it a step (380x570).
        let posterWidth: CGFloat =
            store.settings.detailLayout == .posterFirst ? 380 : 340
        // LTR HStack pins the poster to the physical left and the
        // text column to its right in both UI languages; the text
        // column itself follows the UI direction (Arabic aligns
        // to the right edge of the column).
        return HStack(alignment: .bottom, spacing: 48) {
            PosterImage(urlString: meta.poster, title: meta.name,
                        fallbackURLString: meta.background,
                        qualityOverride: detailQuality,
                        maxPixelSize: 1024)
                .frame(width: posterWidth,
                       height: posterWidth * 1.5)
                .clipShape(RoundedRectangle(cornerRadius: 24,
                                            style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 24,
                                     style: .continuous)
                        .stroke(Color.white.opacity(0.18),
                                lineWidth: 1))
                .shadow(color: .black.opacity(0.55),
                        radius: 28, y: 14)
                // قائمتي fly animation starts from this poster
                // when toggled from the detail action row.
                .background(PosterFrameReporter(metaID: preview.id))
                .allowsHitTesting(false)
            titleBlock
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.layoutDirection,
                             store.settings.language
                                .layoutDirection)
        }
        .environment(\.layoutDirection, .leftToRight)
        // First screen: backdrop visible above, header + the
        // action row fit inside the 60pt top/bottom margins so
        // default focus on Play never scrolls the title away;
        // episodes peek below. A tall title block (two-line
        // title + ratings + cast) simply grows past the minimum.
        .frame(minHeight: 660, alignment: .bottomLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// genres • duration • years • IMDb on one wrapping line.
    private var metaLine: String {
        var parts: [String] = []
        if let genres = meta.genres, !genres.isEmpty {
            parts.append(genres.prefix(3).joined(separator: "، "))
        }
        if let runtime = meta.runtime, !runtime.isEmpty {
            parts.append(runtime)
        }
        if let year = meta.displayYear, !year.isEmpty {
            parts.append(year)
        }
        // IMDb lives in the ratings boxes when they are shown;
        // only repeat it here when no IMDb box is present, so it
        // never appears twice on the page.
        if let rating = meta.imdbRating,
           !ratings.contains(where: { $0.source == .imdb }) {
            parts.append("IMDb "
                         + String(format: "%.1f", rating.value))
        }
        return parts.joined(separator: "  •  ")
    }

    /// Director / status / certification when the add-on sent
    /// them (country/awards are not in the add-on model).
    private var secondaryMetaLine: String? {
        var parts: [String] = []
        if let directors = detail?.director?.values,
           !directors.isEmpty {
            parts.append(store.tr("إخراج: ", "Director: ")
                         + directors.prefix(2)
                            .joined(separator: "، "))
        }
        if let status = detail?.status, !status.isEmpty {
            parts.append(status)
        }
        if let certification = meta.certification,
           !certification.isEmpty {
            parts.append(certification)
        }
        return parts.isEmpty
            ? nil : parts.joined(separator: "  •  ")
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(meta.name)
                .font(.system(size: 76, weight: .bold,
                              design: store.settings
                                  .fontChoice.design))
                .foregroundColor(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.65)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 1320, alignment: .leading)

            if !metaLine.isEmpty {
                Text(metaLine)
                    .font(.system(size: 29, weight: .semibold))
                    .foregroundColor(Color.white.opacity(0.92))
                    // Item 26 (settled): genre • duration • year
                    // on ONE line, like the reference image.
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1320, alignment: .leading)
            }
            if let secondaryMetaLine {
                Text(secondaryMetaLine)
                    .font(.system(size: 27, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.75))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1320, alignment: .leading)
            }

            if !ratings.isEmpty {
                // Origin-style boxes near the meta line; only
                // linked + enabled sources reach this row.
                RatingsChipsRow(ratings: ratings)
            }

            if let description = preferredDescription,
               !description.isEmpty {
                Text(description)
                    .font(.system(size: 29))
                    .foregroundColor(Color.white.opacity(0.92))
                    .lineSpacing(8)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1240, alignment: .leading)
            }

            headerCastRow
        }
    }

    /// Circular cast headshots + names (first 6), each focusable
    /// to the person's works. Falls back to cast names text while
    /// photos load / when the add-on sent names only.
    @ViewBuilder
    private var headerCastRow: some View {
        if !castMembers.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top,
                           spacing: WamdaMetrics.itemSpacing) {
                    ForEach(Array(castMembers.prefix(8))) { person in
                        NavigationLink(value: PersonRef(
                            name: person.name,
                            tmdbPersonID: person.tmdbPersonID,
                            photoURL: person.photoURL)) {
                            DetailFocusRing(
                                palette: store.palette,
                                cornerRadius: 24, maxScale: 1.05) {
                                VStack(spacing: 10) {
                                    PosterImage(
                                        urlString: person.photoURL,
                                        title: person.name,
                                        qualityOverride:
                                            detailQuality,
                                        maxPixelSize: 400)
                                        .frame(width: 120,
                                               height: 120)
                                        .clipShape(Circle())
                                        .overlay(
                                            Circle().stroke(
                                                Color.white
                                                    .opacity(0.25),
                                                lineWidth: 1))
                                    Text(person.name)
                                        .font(.system(
                                            size: 24,
                                            weight: .semibold))
                                        .foregroundColor(.white)
                                        .lineLimit(2)
                                        .minimumScaleFactor(0.8)
                                        .multilineTextAlignment(
                                            .center)
                                        .frame(width: 164)
                                    if let role = person.role,
                                       !role.isEmpty {
                                        Text(person.isDirector
                                             ? store.tr("إخراج",
                                                        "Director")
                                             : role)
                                            .font(.system(size: 23))
                                            .foregroundColor(
                                                Color.white
                                                    .opacity(0.65))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.8)
                                            .multilineTextAlignment(
                                                .center)
                                            .frame(width: 164)
                                    }
                                }
                                .padding(10)
                            }
                        }
                        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                    }
                }
                // Headroom inside the row so the focused cast
                // card's scale + ring are never clipped by the
                // horizontal scroll view; the negative padding
                // below cancels the leading inset so the first
                // card still rests on the text column's edge.
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
            .environment(\.layoutDirection, .leftToRight)
            .padding(.horizontal, -16)
            .frame(maxWidth: 1320, alignment: .leading)
            .focusSection()
        } else if let cast = detail?.cast?.values,
                  !cast.isEmpty {
            Text(store.tr("بطولة: ", "Cast: ")
                 + cast.prefix(6).joined(separator: "، "))
                .font(.system(size: 27))
                .foregroundColor(Color.white.opacity(0.8))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 1240, alignment: .leading)
        } else if castLoaded {
            Text(store.tr(
                "الإضافة ما وفّرت طاقم عمل لهذا العنوان. الصور والأدوار تظهر إذا حفظت توكن TMDB في قسم ربط خدمات التقييم/المزامنة وكان للعنوان معرّف IMDb/TMDB.",
                "The add-on provided no cast for this title. Photos and roles appear with a TMDB token saved in Rating Services/Sync and an IMDb/TMDB id."))
                .font(.system(size: 25))
                .foregroundColor(store.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 1240, alignment: .leading)
        }
    }

    // MARK: Actions (icon-only row)

    /// One row of circular icon-only actions (reference order):
    /// play, trailer, المصدر/info (source list), add-to-list,
    /// watched (eye), like, dislike. Play is
    /// NEVER disabled — a disabled button is unfocusable on tvOS,
    /// which is why Play could not be reached while streams were
    /// loading or filtered out; tapping it explains/scrolls
    /// instead. Every button is a real plain-style Button with
    /// the single accent focus ring, and the row is narrow enough
    /// to always fit on screen.
    private func actions(_ proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 24) {
                // تشغيل — smart one-click play (best stream).
                Button {
                    if let best = bestStream {
                        playStream(best.stream,
                                   addonName: best.addonName)
                    } else if isLoadingStreams {
                        actionNote = store.tr(
                            "جارٍ جلب الروابط من إضافاتك… جرّب بعد لحظات، أو افتح «المصدر» لمتابعة الروابط أول ما توصل.",
                            "Loading streams from your add-ons… try again in a moment, or open Source to watch them arrive.")
                    } else {
                        withAnimation {
                            proxy.scrollTo("streams", anchor: .top)
                        }
                        if !focusStreamList(allowPending: false) {
                            actionNote = store.tr(
                                "ما في رابط جاهز للتشغيل التلقائي حاليًا، ولا رابط قابل للتشغيل في قائمة المصادر.",
                                "No stream is ready for auto-play right now, and no playable stream is in the source list.")
                        }
                    }
                } label: {
                    DetailIconLabel(
                        symbol: "play.fill", palette: store.palette,
                        isPrimary: true, isActive: false)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                .focused($focusedAction, equals: .play)
                .accessibilityLabel(store.settings.playerPreference
                    == .externalInfuse
                    ? store.tr("تشغيل في Infuse", "Play in Infuse")
                    : store.tr("تشغيل", "Play"))

                trailerButton

                // المصدر — icon-only; press scrolls AND moves
                // focus into the stream list.
                Button {
                    withAnimation {
                        proxy.scrollTo("streams", anchor: .top)
                    }
                    if isLoadingStreams && displayedStreams.isEmpty {
                        actionNote = store.tr(
                            "جارٍ جلب الروابط من إضافاتك… أول ما توصل بينتقل التركيز لقائمة المصادر.",
                            "Loading streams from your add-ons… focus will move to the source list as soon as they arrive.")
                    }
                    if !focusStreamList(
                        allowPending: isLoadingStreams),
                       !isLoadingStreams {
                        actionNote = store.tr(
                            "ما في رابط قابل للتشغيل في قائمة المصادر حاليًا.",
                            "No playable stream is in the source list right now.")
                    }
                } label: {
                    DetailIconLabel(
                        symbol: "play.rectangle.on.rectangle",
                        palette: store.palette,
                        isPrimary: false, isActive: false)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                .focused($focusedAction, equals: .source)
                .accessibilityLabel(store.tr("المصدر", "Source"))

                // إضافة للقائمة / في قائمتي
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
                    DetailIconLabel(
                        symbol: store.isInMyList(metaID: preview.id)
                            ? "bookmark.fill" : "plus",
                        palette: store.palette,
                        isPrimary: false,
                        isActive: store.isInMyList(metaID: preview.id))
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                .focused($focusedAction, equals: .myList)
                .accessibilityLabel(
                    store.isInMyList(metaID: preview.id)
                        ? store.tr("في قائمتي", "In My List")
                        : store.tr("إضافة للقائمة", "Add to List"))

                // علّم كمشاهَد — eye icon.
                Button {
                    let watched = store.isWatched(
                        videoID: activeVideoID)
                    store.setWatched(
                        videoID: activeVideoID, watched: !watched,
                        metaID: preview.id, type: preview.type)
                } label: {
                    DetailIconLabel(
                        symbol: store.isWatched(videoID: activeVideoID)
                            ? "eye.fill" : "eye.slash",
                        palette: store.palette,
                        isPrimary: false,
                        isActive: store.isWatched(
                            videoID: activeVideoID))
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                .focused($focusedAction, equals: .watched)
                .accessibilityLabel(
                    store.isWatched(videoID: activeVideoID)
                        ? store.tr("شفته", "Watched")
                        : store.tr("علّم كمشاهَد", "Mark Watched"))

                // أعجبني / ما أعجبني (replaces the star rating;
                // like = Trakt 10, dislike = Trakt 2, tap again
                // to clear).
                Button {
                    toggleVerdict(.like)
                } label: {
                    DetailIconLabel(
                        symbol: verdict == .like
                            ? "hand.thumbsup.fill" : "hand.thumbsup",
                        palette: store.palette,
                        isPrimary: false,
                        isActive: verdict == .like)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                .focused($focusedAction, equals: .like)
                .accessibilityLabel(store.tr("أعجبني", "Like"))

                Button {
                    toggleVerdict(.dislike)
                } label: {
                    DetailIconLabel(
                        symbol: verdict == .dislike
                            ? "hand.thumbsdown.fill" : "hand.thumbsdown",
                        palette: store.palette,
                        isPrimary: false,
                        isActive: verdict == .dislike)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                .focused($focusedAction, equals: .dislike)
                .accessibilityLabel(store.tr("ما أعجبني", "Dislike"))

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()

            // Best-stream badges / loading state under the row.
            if let best = bestStream {
                HStack(spacing: 16) {
                    Text(store.tr("أفضل رابط: \(best.addonName)",
                                  "Best stream: \(best.addonName)"))
                        .font(.system(size: 24, weight: .medium))
                        .foregroundColor(store.palette.secondaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    badgeRow(best.info.badges)
                }
            } else if isLoadingStreams {
                Text(store.tr("جارٍ جلب الروابط…",
                              "Loading streams…"))
                    .font(.system(size: 24))
                    .foregroundColor(store.palette.secondaryText)
            }

            // Arabic subtitles: only the positive is shown;
            // absence of proof is not presented as a warning.
            if arabicSubtitles == true {
                Label(store.tr("ترجمة عربية متوفرة",
                               "Arabic subtitles available"),
                      systemImage: "captions.bubble.fill")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(store.palette.accent)
                    .lineLimit(1)
            }

            if let actionNote {
                Text(actionNote)
                    .font(.system(size: 25))
                    .foregroundColor(store.palette.secondaryText)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1400, alignment: .leading)
            }

            if let debridStatus {
                HStack(spacing: 14) {
                    if debridResolving { ProgressView() }
                    Text(debridStatus)
                        .font(.system(size: 25, weight: .medium))
                        .foregroundColor(store.palette.accent)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 1400, alignment: .leading)
            }
        }
    }

    /// Trailer icon button — always present and focusable.
    /// Focus resting for the configured preview delay (off/1/3/5 s,
    /// default 3) starts a muted inline preview in the full-screen
    /// backdrop; moving focus stops it, select plays fullscreen
    /// with sound. YouTube-only / missing trailers say so honestly
    /// instead of the button vanishing or doing nothing.
    private var trailerButton: some View {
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
            } else if let youtubeTrailerID {
                openYouTubeTrailer(youtubeTrailerID)
            } else {
                // Detail add-on sent no trailer: ask the other
                // add-ons (DiscoveryService) before giving up, so
                // the button is never dead.
                actionNote = store.tr(
                    "جارٍ البحث عن إعلان عند باقي إضافاتك…",
                    "Looking for a trailer from your other add-ons…")
                Task { @MainActor in
                    if let info = await TrailerService
                        .trailer(for: preview, store: store),
                       let found = info.directStream {
                        actionNote = nil
                        playback = PlaybackRequest(
                            stream: found,
                            title: meta.name + store.tr(
                                " — الإعلان", " — Trailer"),
                            type: preview.type,
                            videoID: preview.id + "-trailer",
                            metaID: preview.id, poster: meta.poster,
                            isTrailer: true)
                    } else if let info = await TrailerService
                        .trailer(for: preview, store: store),
                              let ytID = info.youtubeID {
                        actionNote = nil
                        openYouTubeTrailer(ytID)
                    } else {
                        actionNote = store.tr(
                            "ما لقينا إعلانًا لهذا العمل عند إضافاتك ولا TMDB.",
                            "No trailer found from your add-ons or TMDB.")
                    }
                }
            }
        } label: {
            DetailIconLabel(
                symbol: "video.fill", palette: store.palette,
                isPrimary: false, isActive: hasTrailer)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
        .focused($focusedAction, equals: .trailer)
        .accessibilityLabel(store.tr("الإعلان", "Trailer"))
        .onChange(of: focusedAction) { _, focused in
            trailerFocusTask?.cancel()
            if focused == .trailer {
                guard let delay = store.settings
                        .trailerPreviewDelay.seconds,
                      directTrailer != nil else { return }
                trailerFocusTask = Task { @MainActor in
                    try? await Task.sleep(
                        nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled,
                          focusedAction == .trailer else { return }
                    withAnimation { trailerPreviewActive = true }
                }
            } else {
                stopTrailerPreview()
            }
        }
    }

    /// YouTube-only trailer: deep-link the YouTube app
    /// (youtube://), falling back to the https universal link,
    /// and only then an honest Arabic note. Never a dead button.
    /// Note: canOpenURL is not gated on — that needs "youtube" in
    /// LSApplicationQueriesSchemes (Info.plist, cross-file);
    /// open() completion is the source of truth here.
    private func openYouTubeTrailer(_ rawID: String) {
        let id = rawID.filter {
            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
        }
        guard !id.isEmpty else {
            actionNote = store.tr(
                "رابط إعلان يوتيوب من الإضافة غير صالح.",
                "The YouTube trailer link from the add-on is invalid.")
            return
        }
        actionNote = store.tr(
            "جارٍ فتح الإعلان في تطبيق يوتيوب…",
            "Opening the trailer in the YouTube app…")
        let appURL = URL(string: "youtube://www.youtube.com/watch?v=\(id)")
        let webURL = URL(string: "https://www.youtube.com/watch?v=\(id)")
        guard let appURL else { return }
        UIApplication.shared.open(appURL, options: [:]) { opened in
            if opened { return }
            guard let webURL else { return }
            UIApplication.shared.open(webURL, options: [:]) { webOpened in
                if !webOpened {
                    actionNote = store.tr(
                        "ما قدرنا نفتح يوتيوب على هذا الجهاز. ثبّت تطبيق يوتيوب على Apple TV وابحث عن إعلان «\(meta.name)».",
                        "Could not open YouTube on this device. Install the YouTube app on Apple TV and search for the \(meta.name) trailer.")
                }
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

    /// Season chips start at 1: Season 0 (specials) is hidden
    /// unless it is the only season the add-on provided.
    private var seasons: [Int] {
        let all = Array(Set(videos.map { $0.season ?? 1 })).sorted()
        let regular = all.filter { $0 >= 1 }
        return regular.isEmpty ? all : regular
    }

    private var activeSeason: Int {
        if let selectedSeason, seasons.contains(selectedSeason) {
            return selectedSeason
        }
        return seasons.first ?? 1
    }

    private var seasonVideos: [MetaVideo] {
        videos.filter { ($0.season ?? 1) == activeSeason }
    }

    private func episodesSection(_ proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 20) {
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
                            SeasonChipLabel(
                                title: store.tr("الموسم \(season)",
                                                "Season \(season)"),
                                isSelected: season == activeSeason,
                                palette: store.palette)
                        }
                        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                    }
                }
                // Focus-scale headroom inside the row (see the
                // cast row); negative padding on the scroll
                // view keeps the first chip resting exactly on
                // the 90pt side margin.
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
            // LTR row geometry (RTL focus fix, see PosterRow).
            .environment(\.layoutDirection, .leftToRight)
            .padding(.horizontal, -24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()

            // Horizontal landscape episode cards (reference layout).
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top,
                           spacing: WamdaMetrics.itemSpacing) {
                    ForEach(seasonVideos) { video in
                        episodeCard(video, proxy: proxy)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 24)
            }
            .environment(\.layoutDirection, .leftToRight)
            .padding(.horizontal, -24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
        }
        // Items 32/37 reconciled: season chips start from the
        // physical LEFT and episode cards run left-to-right
        // (episode 1 first on the left), in both UI languages.
        // Applying LTR to the whole section (not just the inner
        // rows) also pins the section itself to the left edge
        // instead of RTL-leading = physical right.
        .environment(\.layoutDirection, .leftToRight)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func episodeCard(_ video: MetaVideo,
                             proxy: ScrollViewProxy) -> some View {
        let watched = store.isWatched(videoID: video.id)
        let hideDetails = store.settings.hideSpoilers && !watched
        let progress = store.activeProfile.progress[video.id] ?? 0
        let isSelected = selectedVideoID == video.id
            || (selectedVideoID == nil
                && video.id == seasonVideos.first?.id)
        return Button {
            // Press = play (Rakan: episode press must work):
            // already-active episode with streams ready plays its
            // best stream now; a different episode is selected and
            // its best stream auto-plays when loading finishes
            // (pendingAutoPlayNext in loadStreams). If no stream
            // qualifies, focus lands in the source list instead.
            // Long-press (context menu) = choose source manually.
            if video.id == activeVideoID, !isLoadingStreams,
               let best = bestStream {
                playStream(best.stream, addonName: best.addonName)
            } else {
                pendingAutoPlayNext = true
                selectedVideoID = video.id
                if let season = video.season,
                   seasons.contains(season) {
                    selectedSeason = season
                }
                // Same episode but streams still loading: the
                // .task(id:) will not re-run, loadStreams already
                // in flight picks the flag up on completion.
            }
        } label: {
            DetailFocusRing(palette: store.palette,
                            cornerRadius: 18, maxScale: 1.04) {
                VStack(alignment: .leading, spacing: 10) {
                    ZStack(alignment: .topLeading) {
                        // Still -> backdrop -> poster -> dark
                        // gradient + episode title (PosterImage
                        // placeholder). Never blank white.
                        // Spoiler-hidden episodes skip the still
                        // and use the title artwork instead.
                        PosterImage(
                            urlString: hideDetails
                                ? (meta.background ?? meta.poster)
                                : video.thumbnail,
                            title: hideDetails
                                ? store.tr("حلقة لم تشاهدها بعد",
                                           "Unwatched episode")
                                : video.displayTitle,
                            kind: .backdrop,
                            fallbackURLString: hideDetails
                                ? meta.poster
                                : (meta.background ?? meta.poster),
                            // Episode stills always max quality.
                            qualityOverride: .uhd4k,
                            maxPixelSize: 1600)
                            .frame(width: 480, height: 270)
                        if hideDetails {
                            Color.black.opacity(0.45)
                                .frame(width: 480, height: 270)
                                .allowsHitTesting(false)
                        }
                        // Watched mark overlaid on top of the card.
                        if watched {
                            Image(systemName: "eye.fill")
                                .font(.system(size: 30,
                                              weight: .bold))
                                .foregroundColor(.white)
                                .padding(14)
                                .background(
                                    Circle().fill(
                                        store.palette.accent))
                                .padding(16)
                                .accessibilityLabel(store.tr(
                                    "مشاهَدة", "Watched"))
                        }
                        if progress > 0 && progress < 0.95 {
                            VStack {
                                Spacer()
                                ProgressView(value: progress)
                                    .tint(store.palette.accent)
                                    .padding(.horizontal, 16)
                                    .padding(.bottom, 12)
                            }
                            .frame(width: 480, height: 270)
                        }
                    }
                    .frame(width: 480, height: 270)
                    .cornerRadius(18)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18)
                            .stroke(isSelected
                                    ? store.palette.accent.opacity(0.65)
                                    : .clear,
                                    lineWidth: 3))

                    Text(hideDetails
                         ? "\(video.episodeNumber ?? 0). "
                            + store.tr("حلقة لم تشاهدها بعد",
                                       "Unwatched episode")
                         : "\(video.episodeNumber ?? 0). "
                            + video.displayTitle)
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundColor(store.palette.primaryText)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 480, alignment: .leading)
                    if let detail,
                       let finale = DiscoveryService.finaleBadge(
                           video: video, detail: detail) {
                        Text(finale)
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(.black)
                            .lineLimit(1)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 5)
                            .background(store.palette.accent)
                            .cornerRadius(8)
                    }
                    if let released = video.released {
                        Text(airDateText(released))
                            .font(.system(size: 24))
                            .foregroundColor(
                                store.palette.secondaryText)
                            .lineLimit(1)
                    }
                    if !hideDetails,
                       let overview = episodeOverview(video) {
                        Text(overview)
                            .font(.system(size: 24))
                            .foregroundColor(
                                store.palette.secondaryText)
                            .lineSpacing(4)
                            .lineLimit(3)
                            .minimumScaleFactor(0.9)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                            .frame(width: 480, alignment: .leading)
                    }
                }
                .frame(width: 480, alignment: .leading)
                .padding(8)
            }
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
        .contextMenu {
            Button {
                // Manual source choice for this episode: select
                // it, scroll to the list, move focus into it
                // (after its streams load, if needed).
                pendingAutoPlayNext = false
                let episodeChanged = video.id != activeVideoID
                selectedVideoID = video.id
                if let season = video.season,
                   seasons.contains(season) {
                    selectedSeason = season
                }
                withAnimation {
                    proxy.scrollTo("streams", anchor: .top)
                }
                if episodeChanged {
                    // Rows on screen are the previous episode's;
                    // focus after this episode's streams load.
                    pendingStreamFocus = true
                } else {
                    focusStreamList(
                        allowPending: isLoadingStreams)
                }
            } label: {
                Label(store.tr("اختيار المصدر", "Choose Source"),
                      systemImage: "play.rectangle.on.rectangle")
            }
            Button {
                store.setWatched(
                    videoID: video.id, watched: !watched,
                    metaID: preview.id, type: preview.type)
            } label: {
                Label(watched
                      ? store.tr("علّم كغير مشاهَدة",
                                 "Mark Unwatched")
                      : store.tr("علّم كمشاهَدة", "Mark Watched"),
                      systemImage: watched ? "eye.slash" : "eye.fill")
            }
        }
    }

    /// Arabic episode synopsis when one candidate is Arabic
    /// and the UI is Arabic (items 33/36).
    private func episodeOverview(_ video: MetaVideo) -> String? {
        let candidates = [video.overview, video.description]
            .compactMap { $0 }
            .filter { !$0.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty }
        if store.settings.language == .arabic,
           let arabic = candidates.first(
               where: Self.containsArabic) {
            return arabic
        }
        return candidates.first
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


    // MARK: Cast / similar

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
                    .font(.system(size: 27))
                    .foregroundColor(store.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1500, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 30) {
                        ForEach(castMembers) { person in
                            NavigationLink(value: PersonRef(
                                name: person.name,
                                tmdbPersonID: person.tmdbPersonID,
                                photoURL: person.photoURL)) {
                                DetailFocusRing(
                                    palette: store.palette,
                                    cornerRadius: 18,
                                    maxScale: 1.04) {
                                VStack(spacing: 12) {
                                    PosterImage(
                                        urlString: person.photoURL,
                                        title: person.name,
                                        qualityOverride: detailQuality,
                                        maxPixelSize: 600)
                                        .frame(width: 220, height: 300)
                                        .cornerRadius(18)
                                    Text(person.name)
                                        .font(.system(size: 26,
                                                      weight: .semibold))
                                        .foregroundColor(
                                            store.palette.primaryText)
                                        .lineLimit(2)
                                        .minimumScaleFactor(0.8)
                                        .fixedSize(horizontal: false,
                                                   vertical: true)
                                        .multilineTextAlignment(.center)
                                    if let role = person.role,
                                       !role.isEmpty {
                                        Text(person.isDirector
                                             ? store.tr("إخراج", "Director")
                                             : role)
                                            .font(.system(size: 23))
                                            .foregroundColor(
                                                store.palette.secondaryText)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.center)
                                    }
                                }
                                .frame(width: 230)
                                .padding(6)
                                }
                            }
                            .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 24)
                }
                .environment(\.layoutDirection, .leftToRight)
                .padding(.horizontal, -24)
                .frame(maxWidth: .infinity, alignment: .leading)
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
                // PosterRow carries its own 90pt side margin;
                // cancel the page margin so similar titles rest
                // on the same 90pt line as everything else.
                .padding(.horizontal, -WamdaMetrics.sideMargin)
        } else if similarLoaded {
            VStack(alignment: .leading, spacing: 12) {
                Text(store.tr("قد يعجبك أيضًا", "You May Also Like"))
                    .font(.system(size: 38, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                Text(store.tr(
                    "ما لقينا عناوين مشابهة من إضافاتك لهذا العمل.",
                    "No similar titles found from your add-ons for this title."))
                    .font(.system(size: 27))
                    .foregroundColor(store.palette.secondaryText)
            }
        }
    }

    // MARK: Streams

    private var streamsSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(store.tr("المصدر — روابط المشاهدة من إضافاتك", "Source — streams from your add-ons"))
                .font(.system(size: 38, weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .lineLimit(2)
                .minimumScaleFactor(0.85)

            if let externalPlayerMessage {
                Text(externalPlayerMessage)
                    .font(.system(size: 27))
                    .foregroundColor(store.palette.accent)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1500, alignment: .leading)
            }

            if let debridStatus {
                HStack(spacing: 14) {
                    if debridResolving { ProgressView() }
                    Text(debridStatus)
                        .font(.system(size: 27, weight: .medium))
                        .foregroundColor(store.palette.accent)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 1500, alignment: .leading)
            }

            if store.enabledAddons.isEmpty {
                Text(store.tr("لا توجد إضافات مثبتة بعد.",
                              "No add-ons installed yet."))
                    .font(.system(size: 27))
                    .foregroundColor(store.palette.secondaryText)
            } else if isLoadingStreams {
                ProgressView()
            } else if streamGroups.isEmpty {
                Text(store.tr("إضافاتك ما رجّعت روابط لهذا العنوان.",
                              "Your add-ons returned no streams for this title."))
                    .font(.system(size: 27))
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
                        .font(.system(size: 27))
                        .foregroundColor(store.palette.accent)
                }
                HStack(spacing: 24) {
                    Button {
                        showComparison = true
                    } label: {
                        DetailPillLabel(
                            title: store.tr("مقارنة المصادر",
                                            "Compare Sources"),
                            symbol: "tablecells",
                            palette: store.palette)
                    }
                    .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                    subtitleFilePicker
                    Button {
                        runSpeedTest()
                    } label: {
                        DetailPillLabel(
                            title: speedTesting
                                ? store.tr("جارٍ القياس…",
                                           "Measuring…")
                                : store.tr("قياس سرعة هذا الرابط",
                                           "Test This Stream's Speed"),
                            symbol: "speedometer",
                            palette: store.palette)
                    }
                    .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                }
                .focusSection()
                if let speedTestText {
                    Text(speedTestText)
                        .font(.system(size: 27))
                        .foregroundColor(store.palette.secondaryText)
                        .frame(maxWidth: 1500, alignment: .leading)
                }
                streamControls
                if displayedStreams.isEmpty {
                    Text(store.tr(
                        "ما في روابط تطابق الفلترة الحالية.",
                        "No streams match the current filters."))
                        .font(.system(size: 27))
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
                                    .lineLimit(2)
                                    .minimumScaleFactor(0.85)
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
            DetailPillLabel(title: chosenSubtitleLabel,
                            symbol: "captions.bubble.fill",
                            palette: store.palette)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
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

    /// Subtitle to actually play with (item 38): the chosen file,
    /// else a file in the language remembered for this show,
    /// else nil = player's preferred-language automatic pick.
    private var effectiveSubtitle: AddonSubtitle? {
        if let chosenSubtitle { return chosenSubtitle }
        if let language = store.serverMemory(metaID: preview.id)?
            .subtitleLanguage, !language.isEmpty {
            return subtitles.first {
                $0.lang.lowercased()
                    .hasPrefix(language.lowercased())
            }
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
                playStream(best.stream, addonName: best.addonName)
            } label: {
                DetailFocusRing(palette: store.palette,
                                cornerRadius: 20, maxScale: 1.02) {
                HStack(spacing: 24) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 64))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(store.settings.playerPreference == .externalInfuse
                             ? store.tr("تشغيل ذكي في Infuse",
                                        "Smart Play in Infuse")
                             : store.tr("تشغيل ذكي", "Smart Play"))
                            .font(.system(size: 36, weight: .bold))
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                        Text(store.tr(
                            "أفضل رابط حسب تفضيلاتك من \(best.addonName)",
                            "Best stream for your preferences, from \(best.addonName)"))
                            .font(.system(size: 24))
                            .foregroundColor(.white.opacity(0.85))
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                        badgeRow(best.info.badges)
                    }
                    Spacer()
                }
                .foregroundColor(.white)
                .padding(24)
                .background(store.palette.accent.opacity(0.85))
                .cornerRadius(20)
                }
            }
            .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
            .focused($focusedStreamID, equals: "smart-play")
        }
    }

    private func badgeRow(_ badges: [String]) -> some View {
        HStack(spacing: 10) {
            ForEach(Array(badges.prefix(5)), id: \.self) { badge in
                Text(badge)
                    .font(.system(size: 23, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.45))
                    .cornerRadius(8)
            }
        }
    }

    /// Sort / quality / HDR as press-to-apply chip rows.
    /// The old tvOS Pickers changed value on left/right arrow
    /// navigation (4K -> Dolby -> 1080 wrap bug, item 23): here
    /// arrows only move focus between chips, and the filter
    /// changes ONLY on press. Selected = accent (orange) fill,
    /// focus = scale + accent ring, never a big white box.
    private var streamControls: some View {
        VStack(alignment: .leading, spacing: 16) {
            filterRow(title: store.tr("الترتيب", "Sort")) {
                filterChip(store.tr("الأذكى", "Smart"),
                           selected: sortOrder == .smart) {
                    sortOrder = .smart
                }
                filterChip(store.tr("الجودة", "Quality"),
                           selected: sortOrder == .quality) {
                    sortOrder = .quality
                }
                filterChip(store.tr("الحجم", "Size"),
                           selected: sortOrder == .size) {
                    sortOrder = .size
                }
                filterChip(store.tr("حسب الإضافة", "By Add-on"),
                           selected: sortOrder == .addonOrder) {
                    sortOrder = .addonOrder
                }
            }
            filterRow(title: store.tr("فلتر الجودة",
                                      "Quality Filter")) {
                filterChip(store.tr("الكل", "All"),
                           selected: qualityFilter == nil) {
                    qualityFilter = nil
                }
                filterChip("4K", selected: qualityFilter == 4) {
                    qualityFilter = 4
                }
                filterChip("1080p", selected: qualityFilter == 3) {
                    qualityFilter = 3
                }
                filterChip("720p", selected: qualityFilter == 2) {
                    qualityFilter = 2
                }
                filterChip("SD", selected: qualityFilter == 1) {
                    qualityFilter = 1
                }
            }
            filterRow(title: "HDR") {
                filterChip(store.tr("الكل", "All"),
                           selected: hdrFilter == nil) {
                    hdrFilter = nil
                }
                filterChip("Dolby Vision",
                           selected: hdrFilter == .dolbyVision) {
                    hdrFilter = .dolbyVision
                }
                filterChip("HDR10+",
                           selected: hdrFilter == .hdr10Plus) {
                    hdrFilter = .hdr10Plus
                }
                filterChip("HDR10",
                           selected: hdrFilter == .hdr10) {
                    hdrFilter = .hdr10
                }
                filterChip("HLG", selected: hdrFilter == .hlg) {
                    hdrFilter = .hlg
                }
            }
        }
        .padding(24)
        .background(store.palette.surface.opacity(0.55))
        .cornerRadius(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func filterRow<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 18) {
            Text(title)
                .font(.system(size: 27, weight: .bold))
                .foregroundColor(store.palette.secondaryText)
                .lineLimit(1)
                .frame(width: 230, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
        .focusSection()
    }

    private func filterChip(_ title: String, selected: Bool,
                            action: @escaping () -> Void)
        -> some View {
        Button(action: action) {
            SeasonChipLabel(title: title, isSelected: selected,
                            palette: store.palette)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Turns an infoHash stream into a direct-URL stream via the
    /// configured Debrid provider (user's own key). Direct streams
    /// pass through unchanged. Progress/errors are Arabic and land
    /// in `debridStatus`; nil means "do not play".
    @MainActor
    private func debridResolved(_ stream: AddonStream) async
        -> AddonStream? {
        if stream.isPlayable { return stream }
        guard stream.isDebridResolvable,
              let infoHash = stream.infoHash else { return nil }
        let provider = store.settings.debridProvider
        guard provider != .none else {
            debridStatus = store.tr(
                "هذا رابط تورنت (infoHash) ويحتاج خدمة Debrid عشان يتحوّل لرابط مباشر. اختر Real-Debrid أو TorBox والصق مفتاحك من الإعدادات ← الحسابات ← Debrid.",
                "This is a torrent (infoHash) stream and needs a Debrid service to become a direct link. Pick Real-Debrid or TorBox and paste your key in Settings → Accounts → Debrid.")
            return nil
        }
        guard DebridService.hasKey(for: provider) else {
            debridStatus = store.tr(
                "ما في مفتاح API محفوظ لخدمة \(provider.label). الصقه من الإعدادات ← الحسابات ← Debrid.",
                "No API key saved for \(provider.label). Paste it in Settings → Accounts → Debrid.")
            return nil
        }
        guard !debridResolving else { return nil }
        debridResolving = true
        debridStatus = store.tr(
            "جارٍ تحويل رابط التورنت عبر \(provider.label)… ممكن ياخذ ثواني إذا كان مخزّنًا عندهم.",
            "Converting the torrent stream via \(provider.label)… a few seconds if it is cached with them.")
        defer { debridResolving = false }
        do {
            let url = try await DebridService.resolve(
                settings: store.settings, infoHash: infoHash,
                fileIdx: stream.fileIdx,
                allowUncachedAdd: pendingUncachedHash == infoHash)
            pendingUncachedHash = nil
            debridStatus = nil
            var resolved = stream
            resolved.url = url.absoluteString
            resolved.infoHash = nil
            return resolved
        } catch {
            if DebridService.isUncachedConfirmation(error) {
                pendingUncachedHash = infoHash
                debridStatus = store.tr(
                    "هذا الملف مو مخزّن عند خدمة الديبرد، وإضافته لحسابك ممكن تاخذ وقت. اضغط تشغيل مرة ثانية للتأكيد والإضافة.",
                    "This file is not cached at your debrid service and adding it may take a while. Press play again to confirm and add it.")
            } else {
                // DebridError descriptions are Arabic already.
                debridStatus = (error as? LocalizedError)?
                    .errorDescription ?? error.localizedDescription
            }
            return nil
        }
    }

    private func playStream(_ stream: AddonStream,
                            addonName: String? = nil) {
        guard stream.isPlayable || stream.isDebridResolvable
        else { return }
        // Existing title/metadata parsing: dvProfileLabel is
        // "Profile 7 FEL" when the stream name/title/description
        // carries a Profile 7 / P7 FEL / FEL hint.
        let info = StreamParser.parse(stream)
        // ذاكرة السيرفر: remember signature + subtitle choice.
        if let addonName {
            store.rememberServer(
                metaID: preview.id, addonName: addonName,
                info: info,
                subtitleLanguage: chosenSubtitle?.lang
                    ?? store.serverMemory(metaID: preview.id)?
                        .subtitleLanguage
                    ?? store.settings.preferredSubtitleLanguage)
        }
        Task { @MainActor in
            guard let ready = await debridResolved(stream)
            else { return }
            // Every play path funnels through here (Play, smart
            // play, episode press, stream row, comparison), so
            // this is the one routing decision: the external-
            // Infuse preference as before, plus — only when the
            // user turned it on (default off) — Dolby Vision
            // Profile 7/FEL streams, which Infuse presents
            // natively. playInInfuse forwards the resume
            // position and the chosen/preferred subtitle file
            // exactly as the manual Infuse button does.
            // Everything else stays on the internal player.
            let routeToInfuse =
                store.settings.playerPreference == .externalInfuse
                || (store.settings.routeProfile7ToInfuse
                    && info.dvProfileLabel == "Profile 7 FEL")
            if routeToInfuse {
                await playInInfuse(ready)
            } else {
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
                    stream: ready,
                    title: meta.name,
                    type: preview.type,
                    videoID: activeVideoID,
                    metaID: preview.id,
                    poster: meta.poster,
                    resumeSeconds: resume,
                    subtitles: subtitles,
                    genres: meta.genres ?? [],
                    hasNextEpisode: nextVideo != nil,
                    preferredSubtitleURL: effectiveSubtitle?.url
                        ?? selectedSubtitleURL,
                    preferredSubtitleTrackName:
                        effectiveSubtitle?.trackName)
            }
        }
    }

    private func streamRow(_ ranked: RankedStream) -> some View {
        let stream = ranked.stream
        return HStack(spacing: 20) {
        Button {
            playStream(stream, addonName: ranked.addonName)
        } label: {
            DetailFocusRing(palette: store.palette,
                            cornerRadius: 16, maxScale: 1.015) {
            HStack(spacing: 20) {
                Image(systemName: stream.isPlayable
                      ? "play.fill"
                      : (stream.isDebridResolvable
                         ? "bolt.fill" : "play.slash"))
                    .foregroundColor(stream.isPlayable
                                     || stream.isDebridResolvable
                                     ? store.palette.accent
                                     : store.palette.secondaryText)
                VStack(alignment: .leading, spacing: 4) {
                    Text(stream.displayName)
                        .font(.system(size: 28))
                        .foregroundColor(store.palette.primaryText)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .fixedSize(horizontal: false, vertical: true)
                    if let description = stream.description, !description.isEmpty {
                        Text(description)
                            .font(.system(size: 24))
                            .foregroundColor(store.palette.secondaryText)
                            .lineLimit(3)
                            .minimumScaleFactor(0.9)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                    }
                    if !ranked.info.badges.isEmpty {
                        badgeRow(ranked.info.badges)
                    }
                    if stream.isDebridResolvable {
                        Text(store.settings.debridProvider == .none
                             ? store.tr(
                                "رابط تورنت — فعّل Debrid من الإعدادات ← الحسابات عشان يشتغل",
                                "Torrent stream — enable Debrid in Settings → Accounts to play it")
                             : store.tr(
                                "رابط تورنت — يتحوّل عبر \(store.settings.debridProvider.label) عند التشغيل",
                                "Torrent stream — converted via \(store.settings.debridProvider.label) on play"))
                            .font(.system(size: 24))
                            .foregroundColor(store.palette.secondaryText)
                    } else if !stream.isPlayable {
                        Text(store.tr("رابط غير مباشر — غير قابل للتشغيل في Wamda",
                                      "No direct URL — not playable in Wamda"))
                            .font(.system(size: 24))
                            .foregroundColor(store.palette.secondaryText)
                    }
                }
                Spacer()
                if store.settings.showQualityBadge,
                   let quality = qualityHint(stream) {
                    Text(quality)
                        .font(.system(size: 24, weight: .bold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(store.palette.accent.opacity(0.25))
                        .cornerRadius(8)
                }
            }
            .padding(22)
            .frostedGlass(cornerRadius: 16)
            }
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
        .focused($focusedStreamID, equals: ranked.id)
        // Debrid rows stay focusable even without a provider so a
        // tap explains how to enable it instead of dead-ending.
        .disabled(!stream.isPlayable && !stream.isDebridResolvable)

        // Per-stream external player action, available regardless of the
        // default player preference. Torrent rows resolve via
        // Debrid first, then hand the direct URL to Infuse.
        Button {
            Task { @MainActor in
                if let ready = await debridResolved(stream) {
                    await playInInfuse(ready)
                }
            }
        } label: {
            DetailFocusRing(palette: store.palette,
                            cornerRadius: 16, maxScale: 1.03) {
            VStack(spacing: 8) {
                Image(systemName: "arrow.up.forward.app.fill")
                    .font(.system(size: 32))
                Text(store.tr("تشغيل في Infuse", "Play in Infuse"))
                    .font(.system(size: 24, weight: .semibold))
                    .multilineTextAlignment(.center)
            }
            .foregroundColor(store.palette.accent)
            .frame(width: 200)
            .padding(.vertical, 22)
            .frostedGlass(cornerRadius: 16)
            }
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
        .disabled(!stream.isPlayable && !stream.isDebridResolvable)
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
    @MainActor
    private func playInInfuse(_ stream: AddonStream) async {
        guard stream.isPlayable, let streamURL = stream.url else { return }
        guard ExternalPlayerService.isInfuseAvailable else {
            externalPlayerMessage = store.tr(
                "Infuse غير مثبّت على هذا الجهاز. ثبّته من App Store (إصدار 8.4.7 أو أحدث) أو شغّل الرابط بمشغّل Wamda الداخلي.",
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

        let preferred = store.serverMemory(metaID: preview.id)?
            .subtitleLanguage
            ?? store.settings.preferredSubtitleLanguage
        let subtitle = effectiveSubtitle ?? subtitles.first {
            $0.lang.lowercased().hasPrefix(preferred.lowercased())
        } ?? subtitles.first

        let opened = await ExternalPlayerService.openInInfuse(
            streamURL: streamURL,
            positionSeconds: positionSeconds,
            filename: filename,
            subtitleURL: subtitle?.url)

        if !opened {
            externalPlayerMessage = store.tr(
                "ما قدرنا نفتح Infuse. تأكد إنه مثبّت ومحدّث، أو جرّب مشغّل Wamda الداخلي.",
                "Could not open Infuse. Make sure it is installed and up to date, or try Wamda's built-in player.")
        } else if !stream.requestHeaders.isEmpty {
            externalPlayerMessage = store.tr(
                "تنبيه: هذا الرابط يحتاج هيدرز خاصة ما تنتقل لـ Infuse، فممكن يفشل هناك. مشغّل Wamda الداخلي يدعمها.",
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

    @MainActor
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

    @MainActor
    private func loadStreams() async {
        guard !store.enabledAddons.isEmpty else {
            pendingAutoPlayNext = false
            pendingStreamFocus = false
            return
        }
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
        // Consume the pending intents exactly once: a flag left
        // set after this load would steal focus on the next
        // episode's load, long after the press that asked.
        let shouldAutoPlay = pendingAutoPlayNext
        let shouldFocusStreams = pendingStreamFocus
        pendingAutoPlayNext = false
        pendingStreamFocus = false
        if shouldAutoPlay {
            if let best = bestStream {
                playStream(best.stream, addonName: best.addonName)
            } else {
                // Nothing auto-qualifies: land focus in the
                // source list so the episode press still ends
                // somewhere useful. No target = focus stays on
                // the episode card (predictable, no trap).
                focusStreamList(allowPending: false)
            }
        } else if shouldFocusStreams {
            focusStreamList(allowPending: false)
        }
    }
}


/// Focus treatment for Detail cards/rows: the palette's single
/// accent ring plus a scale capped per surface, so a full-width
/// stream row does not swell past the side margins (and get
/// clipped) the way an uncapped card scale would. Plain button
/// style everywhere means no system white focus box; the ring
/// and the scale are the whole cursor.
struct DetailFocusRing<Content: View>: View {
    @Environment(\.isFocused) private var isFocused
    let palette: ThemePalette
    var cornerRadius: CGFloat = 18
    var maxScale: CGFloat = 1.05
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius,
                                 style: .continuous)
                    .stroke(isFocused ? palette.focusRingColor
                            : Color.clear,
                            lineWidth: palette.focusBorderWidth))
            .scaleEffect(isFocused
                         ? min(palette.focusScale, maxScale) : 1.0)
            .animation(.easeOut(
                duration: palette.focusAnimationDuration),
                value: isFocused)
    }
}

/// Circular icon-only action label. Focus = the palette's single
/// ring colour over its focus fill, subtle scale (<=1.05); the
/// primary (Play) button is a larger accent disc.
struct DetailIconLabel: View {
    @Environment(\.isFocused) private var isFocused
    let symbol: String
    let palette: ThemePalette
    let isPrimary: Bool
    let isActive: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: isPrimary ? 42 : 34,
                          weight: .semibold))
            .foregroundColor(
                isPrimary ? .white
                    : (isActive ? palette.accent
                       : palette.primaryText))
            .frame(width: isPrimary ? 112 : 92,
                   height: isPrimary ? 112 : 92)
            .background(
                Circle().fill(
                    isPrimary ? palette.accent
                        : (isFocused ? palette.focusFillColor
                           : palette.surface)))
            .overlay(
                Circle().stroke(
                    isFocused ? palette.focusRingColor
                        : Color.white.opacity(0.14),
                    lineWidth: isFocused
                        ? palette.focusBorderWidth : 1))
            .scaleEffect(isFocused
                         ? min(palette.focusScale, 1.05) : 1.0)
            .animation(.easeOut(
                duration: palette.focusAnimationDuration),
                value: isFocused)
    }
}

/// Pill label for secondary Detail buttons (compare/subtitles/
/// speed) with the same single focus ring.
struct DetailPillLabel: View {
    @Environment(\.isFocused) private var isFocused
    let title: String
    let symbol: String
    let palette: ThemePalette

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.system(size: 27, weight: .semibold))
            .foregroundColor(palette.primaryText)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 28)
            .frame(minWidth: 360, minHeight: 76)
            .background(
                Capsule().fill(isFocused ? palette.focusFillColor
                               : palette.surface))
            .overlay(
                Capsule().stroke(
                    isFocused ? palette.focusRingColor
                        : Color.white.opacity(0.14),
                    lineWidth: isFocused
                        ? palette.focusBorderWidth : 1))
            .scaleEffect(isFocused
                         ? min(palette.focusScale, 1.05) : 1.0)
            .animation(.easeOut(
                duration: palette.focusAnimationDuration),
                value: isFocused)
    }
}

/// Season chip with visible focus (selected = accent fill,
/// focused = single accent ring; never both cursors at once
/// beyond the one ring colour).
struct SeasonChipLabel: View {
    @Environment(\.isFocused) private var isFocused
    let title: String
    let isSelected: Bool
    let palette: ThemePalette

    var body: some View {
        Text(title)
            .font(.system(size: 28, weight: .semibold))
            .foregroundColor(isSelected ? .black
                             : palette.primaryText)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
            // Season/filter chips are never under 56 tall.
            .frame(minHeight: WamdaMetrics.chipMinHeight)
            .background(
                Capsule().fill(isSelected ? palette.accent
                               : (isFocused ? palette.focusFillColor
                                  : palette.surface)))
            .overlay(
                Capsule().stroke(
                    isFocused ? palette.focusRingColor
                        : Color.clear,
                    lineWidth: palette.focusBorderWidth))
            .scaleEffect(isFocused
                         ? min(palette.focusScale, 1.05) : 1.0)
            .animation(.easeOut(
                duration: palette.focusAnimationDuration),
                value: isFocused)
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
