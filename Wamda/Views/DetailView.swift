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
    // Default = the add-ons' own order; onAppear replaces this
    // with the saved setting (itself migrated to addonOrder).
    @State private var sortOrder: StreamSortOrder = .addonOrder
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
    /// "my-settings"). Source / episode-source presses move FOCUS
    /// here, not just scroll — scrolling alone left focus behind
    /// on the action row (audit item).
    @FocusState private var focusedStreamID: String?
    /// Source was pressed before streams arrived: focus the list
    /// as soon as loadStreams finishes.
    @State private var pendingStreamFocus = false
    /// Note under the «إعداداتي» card when no link matches.
    @State private var mySettingsNote: String?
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

    /// Move focus into the stream list («إعداداتي» card first,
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
        } else if mySettingsStream != nil {
            target = "my-settings"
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

    /// Local identity of the active item: selected episode,
    /// else the item itself. Watched/progress/playback key on
    /// this; add-on stream requests use `streamRequestID`.
    private var activeVideoID: String {
        // Default episode = first of the default season (first
        // season >= 1; Season 0 specials only if nothing else),
        // matching what the episodes row shows selected.
        selectedVideoID ?? seasonVideos.first?.id
            ?? videos.first?.id ?? preview.id
    }

    private var activeVideo: MetaVideo? {
        videos.first { $0.id == activeVideoID }
    }

    /// ID add-ons are queried with for streams/subtitles, or
    /// nil when there is nothing legitimate to ask for yet.
    /// For a series that means: no episode known/selected yet
    /// (detail still loading, or meta carried no videos) —
    /// never fall back to the series-level ID, which stream
    /// add-ons either reject or answer with wrong/season-pack
    /// results that then flash/replace the episode's streams.
    /// Episode IDs prefer IMDb form `tt…:S:E` (see
    /// `MetaVideo.streamRequestID`).
    private var streamRequestID: String? {
        if let activeVideo {
            return activeVideo.streamRequestID(
                imdbID: detail?.resolvedIMDbID
                    ?? preview.resolvedIMDbID)
        }
        let isEpisodic = preview.type == "series"
            || detail?.type == "series" || !videos.isEmpty
        return isEpisodic ? nil : preview.id
    }

    /// Episode after the active one, for تخطي النهاية والحلقة التالية.
    private var nextVideo: MetaVideo? {
        guard let index = videos.firstIndex(
            where: { $0.id == activeVideoID }),
              index + 1 < videos.count else { return nil }
        return videos[index + 1]
    }

    /// Episode before the active one, for the player's
    /// previous-episode control.
    private var previousVideo: MetaVideo? {
        guard let index = videos.firstIndex(
            where: { $0.id == activeVideoID }),
              index > 0 else { return nil }
        return videos[index - 1]
    }

    /// Player next/previous (and outro skip → next): close the
    /// player, select that episode, and auto-play the link
    /// matching «إعداداتي» once its streams finish loading
    /// (pendingAutoPlayNext in loadStreams; no match = focus
    /// lands in the source list instead of a dead end).
    private func moveToEpisode(_ video: MetaVideo?) {
        guard let video else { return }
        pendingAutoPlayNext = true
        playback = nil
        selectedVideoID = video.id
        if let season = video.season { selectedSeason = season }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Approved mockup order, rich but organized:
                // hero (poster + transparent right-side
                // title/ratings/synopsis/cast/icon actions),
                // then seasons/episodes, similar strip, and
                // finally the source list. One column, generous
                // section spacing — nothing competes.
                VStack(alignment: .leading, spacing: 48) {
                    header(proxy)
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
            // Item 5: exactly ONE focus indicator. No
            // .defaultFocus here — it competed with the manual
            // initial-focus assignment in onAppear and could
            // paint a second highlighted element. Initial focus
            // is set once, manually, below; every button draws
            // its single snowy-glass ring via
            // SnowyGlassFocusButtonStyle and labels draw none.
        }
        .background { detailBackdrop }
        // Menu/back pops exactly this page (never exits the app).
        .onExitCommand { dismiss() }
        .fullScreenCover(item: $playback) { request in
            PlayerView(request: request,
                       onNextEpisode: nextVideo == nil
                           ? nil : { moveToEpisode(nextVideo) },
                       onPreviousEpisode: previousVideo == nil
                           ? nil : { moveToEpisode(previousVideo) })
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
        .onChange(of: focusedAction) { _, action in
            // One focus owner at a time: returning to the action
            // row clears any stale stream-list focus target.
            if action != nil { focusedStreamID = nil }
        }
        .onDisappear { stopTrailerPreview() }
        .onChange(of: playback) { _, newValue in
            if newValue != nil { stopTrailerPreview() }
        }
        .task { await loadDetail() }
        // Keyed on the request ID, not the local video ID: a
        // series issues no request at all until an episode is
        // known (nil), and switching episode cancels/restarts.
        .task(id: streamRequestID) { await loadStreams() }
    }

    /// Detail artwork as a full-screen background (both layouts),
    /// scrimmed into the theme background so text stays readable.
    /// Hit-testing off: artwork/gradient/preview must never sit in
    /// the focus path or swallow remote presses.
    private var detailBackdrop: some View {
        ZStack {
            Color.black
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
            // Black cinematic scrims: gentle at the top so the
            // artwork breathes, deep at the bottom where the
            // sections scroll, and darkened on the physical
            // right where the title text sits (both languages
            // keep the text right of the poster).
            LinearGradient(
                colors: [Color.black.opacity(0.30),
                         Color.black.opacity(0.62),
                         Color.black],
                startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            LinearGradient(
                colors: [Color.black.opacity(0.58), .clear],
                startPoint: UnitPoint(x: 1, y: 0.5),
                endPoint: UnitPoint(x: 0.42, y: 0.5))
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

    private func header(_ proxy: ScrollViewProxy) -> some View {
        // Reference poster is 320x480; the poster-first layout
        // setting only enlarges it a step (360x540).
        let posterWidth: CGFloat =
            store.settings.detailLayout == .posterFirst ? 360 : 320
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
                        .stroke(LinearGradient(
                            colors: [Color.white.opacity(0.45),
                                     Color.white.opacity(0.10)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing),
                                lineWidth: 1.5))
                .shadow(color: .black.opacity(0.65),
                        radius: 32, y: 16)
                // قائمتي fly animation starts from this poster
                // when toggled from the detail action row.
                .background(PosterFrameReporter(metaID: preview.id))
                .allowsHitTesting(false)
            // Right side, no box: title, meta, ratings,
            // synopsis, cast circles and the icon action row
            // sit transparent directly over the backdrop
            // (Rakan, 2026-12-22 — the frosted panel/frame
            // around the title + synopsis is removed; the
            // backdrop's right-side scrim keeps text readable).
            titleBlock(proxy)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.layoutDirection,
                             store.settings.language
                                .layoutDirection)
        }
        .environment(\.layoutDirection, .leftToRight)
        // First screen: backdrop visible above, hero header
        // fits inside the 60pt top/bottom margins so initial
        // focus on Play never scrolls the title away; episodes
        // peek below. A tall header (two-line title + cast)
        // simply grows past the minimum.
        .frame(minHeight: 680, alignment: .bottomLeading)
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
        // IMDb renders as a yellow star beside this line
        // (metaLineIMDb), only when no IMDb ratings box is
        // present, so it never appears twice on the page.
        return parts.joined(separator: "  •  ")
    }

    /// IMDb value for the meta line's yellow star, when the
    /// ratings boxes don't already carry IMDb.
    private var metaLineIMDb: String? {
        guard let rating = meta.imdbRating,
              !ratings.contains(where: { $0.source == .imdb })
        else { return nil }
        return String(format: "%.1f", rating.value)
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

    private func titleBlock(_ proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(meta.name)
                .font(.system(size: 64, weight: .bold,
                              design: store.settings
                                  .fontChoice.design))
                .foregroundColor(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.65)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 1320, alignment: .leading)

            if !metaLine.isEmpty || metaLineIMDb != nil {
                HStack(spacing: 18) {
                    if !metaLine.isEmpty {
                        Text(metaLine)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    if let metaLineIMDb {
                        IMDbStarRating(text: metaLineIMDb,
                                       size: 29)
                    }
                }
                .font(.system(size: 29, weight: .semibold))
                .foregroundColor(Color.white.opacity(0.92))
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
                    .font(.system(size: 27))
                    .foregroundColor(Color.white.opacity(0.92))
                    .lineSpacing(6)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1240, alignment: .leading)
            }

            headerCastRow

            // Icon action row closes the header (play, trailer,
            // source, list, watched, like, dislike).
            actions(proxy)
        }
    }

    /// Circular cast headshots + names (first 6), each focusable
    /// to the person's works. Falls back to cast names text while
    /// photos load / when the add-on sent names only.
    @ViewBuilder
    private var headerCastRow: some View {
        if !castMembers.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 24) {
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
                                        title: "",
                                        maxPixelSize: 300)
                                        .frame(width: 96,
                                               height: 96)
                                        .clipShape(Circle())
                                        .overlay(
                                            Circle().stroke(
                                                LinearGradient(
                                                    colors: [
                                                        Color.white
                                                            .opacity(0.5),
                                                        Color.white
                                                            .opacity(0.12)],
                                                    startPoint: .topLeading,
                                                    endPoint: .bottomTrailing),
                                                lineWidth: 1.5))
                                        .shadow(color: .black
                                                    .opacity(0.45),
                                                radius: 12, y: 6)
                                    Text(person.name)
                                        .font(.system(
                                            size: 24,
                                            weight: .semibold))
                                        .foregroundColor(.white)
                                        .lineLimit(2)
                                        .minimumScaleFactor(0.8)
                                        .multilineTextAlignment(
                                            .center)
                                        .frame(width: 140)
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
                                            .frame(width: 140)
                                    }
                                }
                                .padding(10)
                            }
                        }
                        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 24, scale: 1.04))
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
            // Cast starts at the panel's leading edge —
            // physical right in Arabic, like seasons/episodes.
            .defaultScrollAnchor(.leading)
            .padding(.horizontal, -16)
            .frame(maxWidth: .infinity, alignment: .leading)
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
    /// the single snowy-glass focus ring, and the row is narrow enough
    /// to always fit on screen.
    private func actions(_ proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 24) {
                // تشغيل — one-click play of the «إعداداتي» match.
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
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 56, scale: 1.05))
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
                        symbol: "server.rack",
                        palette: store.palette,
                        isPrimary: false, isActive: false)
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 56, scale: 1.05))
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
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 56, scale: 1.05))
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
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 56, scale: 1.05))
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
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 56, scale: 1.05))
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
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 56, scale: 1.05))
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
                    .foregroundColor(Color.white)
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
                        .foregroundColor(Color.white)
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
            playTrailerInApp()
        } label: {
            DetailIconLabel(
                symbol: "video.fill", palette: store.palette,
                isPrimary: false, isActive: hasTrailer)
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 56, scale: 1.05))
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

    /// Item 22: the trailer opens IN-APP directly. Route order:
    /// (1) direct stream from this add-on's meta, (2) direct
    /// stream from any other add-on (TrailerService checks them
    /// before TMDB), both played fullscreen in Wamda's own
    /// player. (3) Only when the sole trailer anywhere is a
    /// YouTube id: tvOS has no WebKit/WKWebView and no Safari,
    /// so an in-app YouTube embed is not feasible on this
    /// platform, and extracting the YouTube stream would break
    /// YouTube's terms — the honest legitimate route left is
    /// the YouTube app deep link, labelled as such.
    private func playTrailerInApp() {
        if let trailer = directTrailer {
            presentTrailer(trailer)
            return
        }
        actionNote = store.tr(
            "جارٍ البحث عن إعلان يشتغل داخل التطبيق عند إضافاتك…",
            "Looking for a trailer that plays in-app from your add-ons…")
        Task { @MainActor in
            let info = await TrailerService
                .trailer(for: preview, store: store)
            if let found = info?.directStream, found.isPlayable {
                actionNote = nil
                presentTrailer(found)
            } else if let ytID = info?.youtubeID ?? youtubeTrailerID {
                openYouTubeTrailer(ytID)
            } else {
                actionNote = store.tr(
                    "ما لقينا إعلانًا لهذا العمل عند إضافاتك ولا TMDB.",
                    "No trailer found from your add-ons or TMDB.")
            }
        }
    }

    private func presentTrailer(_ stream: AddonStream) {
        playback = PlaybackRequest(
            stream: stream,
            title: meta.name + store.tr(" — الإعلان",
                                        " — Trailer"),
            type: preview.type,
            videoID: preview.id + "-trailer",
            metaID: preview.id, poster: meta.poster,
            isTrailer: true)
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
            "هذا الإعلان متوفر على يوتيوب فقط، وApple TV ما يدعم تشغيل يوتيوب داخل التطبيقات — جارٍ فتحه في تطبيق يوتيوب…",
            "This trailer is YouTube-only, and Apple TV cannot embed YouTube inside apps — opening it in the YouTube app…")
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
            Text(store.tr("الحلقات", "Episodes"))
                .font(.system(size: 38, weight: .bold))
                .foregroundColor(.white)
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
                        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 999, scale: 1.05))
                    }
                }
                // Focus-scale headroom inside the row (see the
                // cast row); negative padding on the scroll
                // view keeps the first chip resting exactly on
                // the 90pt side margin.
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
            // Item 7: RTL — chips start at the physical RIGHT
            // in Arabic (leading = right) and run leftwards.
            .defaultScrollAnchor(.leading)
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
            // Item 7: episode 1 rests at the physical RIGHT in
            // Arabic; later episodes run leftwards and the row
            // scrolls that way. defaultScrollAnchor(.leading)
            // pins the initial offset to the leading (right)
            // edge so the row never opens pre-scrolled.
            .defaultScrollAnchor(.leading)
            .padding(.horizontal, -24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
        }
        // Item 7 (supersedes the old LTR pin): the whole
        // section follows the UI language — Arabic is fully
        // RTL starting from the right, English LTR from the
        // left. Card text alignment follows automatically.
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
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
                                .foregroundColor(.black)
                                .padding(14)
                                .background(
                                    Circle().fill(
                                        Color.white))
                                .padding(16)
                                .accessibilityLabel(store.tr(
                                    "مشاهَدة", "Watched"))
                        }
                        if progress > 0 && progress < 0.95 {
                            VStack {
                                Spacer()
                                ProgressView(value: progress)
                                    .tint(Color.white)
                                    .padding(.horizontal, 16)
                                    .padding(.bottom, 12)
                            }
                            .frame(width: 480, height: 270)
                        }
                    }
                    .frame(width: 480, height: 270)
                    .cornerRadius(18)
                    // Selected marker is a small snow check, NOT
                    // a ring: the focus ring is the only ring
                    // on the page (items 5/8), so a selected +
                    // focused card never shows two outlines.
                    .overlay(alignment: .topTrailing) {
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 34,
                                              weight: .bold))
                                .foregroundColor(.white)
                                .background(Circle().fill(
                                    Color.black.opacity(0.55)))
                                .padding(14)
                                .accessibilityLabel(store.tr(
                                    "الحلقة المختارة",
                                    "Selected episode"))
                        }
                    }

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
                            .background(Color.white)
                            .cornerRadius(8)
                    }
                    // Under the still: synopsis first, then the
                    // release date (Rakan's order).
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
                    if let released = video.released {
                        Text(airDateText(released))
                            .font(.system(size: 24))
                            .foregroundColor(
                                store.palette.secondaryText)
                            .lineLimit(1)
                    }
                }
                .frame(width: 480, alignment: .leading)
                .padding(8)
            }
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 18, scale: 1.04))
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
                      systemImage: "server.rack")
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
                                        title: "",
                                        maxPixelSize: 520)
                                        .frame(
                                            width: WamdaMetrics
                                                .castCardWidth,
                                            height: WamdaMetrics
                                                .castCardHeight)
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
                                .frame(width: WamdaMetrics
                                    .castCardWidth)
                                .padding(6)
                                }
                            }
                            .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 18, scale: 1.04))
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
                    .foregroundColor(.white)
                Text(store.tr(
                    "ما لقينا عناوين مشابهة من إضافاتك لهذا العمل.",
                    "No similar titles found from your add-ons for this title."))
                    .font(.system(size: 27))
                    .foregroundColor(.white.opacity(0.7))
            }
        }
    }

    // MARK: Streams

    private var streamsSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(store.tr("المصدر — روابط المشاهدة من إضافاتك", "Source — streams from your add-ons"))
                .font(.system(size: 38, weight: .bold))
                .foregroundColor(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.85)

            if let externalPlayerMessage {
                Text(externalPlayerMessage)
                    .font(.system(size: 27))
                    .foregroundColor(Color.white)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1500, alignment: .leading)
            }

            if let debridStatus {
                HStack(spacing: 14) {
                    if debridResolving { ProgressView() }
                    Text(debridStatus)
                        .font(.system(size: 27, weight: .medium))
                        .foregroundColor(Color.white)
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
                mySettingsCard
                if let mySettingsNote {
                    Text(mySettingsNote)
                        .font(.system(size: 27))
                        .foregroundColor(.white.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 1500, alignment: .leading)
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
                    .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 38, scale: 1.04))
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
                    .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 38, scale: 1.04))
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
                        // Group by add-on identity (manifest URL),
                        // not name: same-named add-ons (two
                        // configs of one service) each keep their
                        // own group instead of merging/duplicating.
                        let groupStreams = displayedStreams.filter {
                            $0.addonID == group.addon.id
                        }
                        if !groupStreams.isEmpty {
                        VStack(alignment: .leading, spacing: 18) {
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
        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 38, scale: 1.04))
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

    /// Item 12: «إعداداتي» card (replaces «تشغيل ذكي»). It
    /// shows the link that matches the user's chosen filters —
    /// the auto-select filters from Settings AND the quality /
    /// HDR filter chips below the card — with the matched link
    /// named under the title. Pressing it auto-plays exactly
    /// that source (through playStream, so Debrid resolution,
    /// server memory and the Infuse preference all still apply).
    /// No match: the card stays, says so, and pressing it
    /// explains instead of playing something off-filter.
    private var mySettingsStream: RankedStream? {
        // Candidates must pass the Settings auto filters and be
        // auto-playable; the chips below narrow them further.
        let candidates = rankedStreams.filter { ranked in
            StreamRanker.isAutoCandidate(
                stream: ranked.stream, settings: store.settings)
                && StreamRanker.passesAutoFilters(
                    info: ranked.info, settings: store.settings)
                && (qualityFilter == nil
                    || ranked.info.qualityRank == qualityFilter)
                && (hdrFilter == nil
                    || ranked.info.hdr == hdrFilter)
        }
        // Server memory wins inside the matching set (same rule
        // as bestStream), else the highest-ranked match.
        if let best = bestStream,
           candidates.contains(where: { $0.id == best.id }) {
            return best
        }
        return candidates.max { $0.score < $1.score }
    }

    /// Human summary of the filters the card matched against.
    private var mySettingsFilterSummary: String {
        let settings = store.settings
        var parts: [String] = []
        func rankLabel(_ rank: Int) -> String {
            switch rank {
            case 4: return "4K"
            case 3: return "1080p"
            case 2: return "720p"
            case 1: return "SD"
            default: return store.tr("أي جودة", "Any quality")
            }
        }
        if let qualityFilter {
            parts.append(rankLabel(qualityFilter))
        } else if settings.autoOnly4KRemux {
            parts.append(store.tr("4K ريمكس فقط", "4K remux only"))
        } else {
            if settings.autoMinQualityRank > 0 {
                parts.append(store.tr(
                    "من \(rankLabel(settings.autoMinQualityRank))",
                    "From \(rankLabel(settings.autoMinQualityRank))"))
            }
            if settings.autoMaxQualityRank < 4 {
                parts.append(store.tr(
                    "حتى \(rankLabel(settings.autoMaxQualityRank))",
                    "Up to \(rankLabel(settings.autoMaxQualityRank))"))
            }
            if parts.isEmpty {
                parts.append(settings.preferredQuality == .auto
                    ? store.tr("أفضل جودة متاحة", "Best available")
                    : settings.preferredQuality.label)
            }
        }
        if let hdrFilter {
            parts.append(hdrFilter.label)
        } else {
            switch settings.autoPreferredHDR {
            case .any:
                if settings.preferDolbyVision {
                    parts.append("Dolby Vision")
                }
            case .dolbyVision: parts.append("Dolby Vision")
            case .hdr10: parts.append("HDR10")
            case .hdr10Plus: parts.append("HDR10+")
            case .sdr: parts.append("SDR")
            }
        }
        if settings.preferRemuxStreams, !settings.autoOnly4KRemux {
            parts.append("Remux")
        }
        if settings.autoExcludeLowQuality {
            parts.append(store.tr("بدون جودة رديئة",
                                  "No low quality"))
        }
        if settings.maxStreamSizeGB > 0 {
            parts.append(store.tr(
                "حتى \(String(format: "%.0f", settings.maxStreamSizeGB)) GB",
                "Up to \(String(format: "%.0f", settings.maxStreamSizeGB)) GB"))
        }
        return parts.joined(separator: " • ")
    }

    @ViewBuilder
    private var mySettingsCard: some View {
        let matched = mySettingsStream
        Button {
            if let matched {
                mySettingsNote = nil
                playStream(matched.stream,
                           addonName: matched.addonName)
            } else {
                mySettingsNote = store.tr(
                    "ما في رابط يطابق إعداداتك والفلاتر المختارة تحت (\(mySettingsFilterSummary)). غيّر الفلاتر تحت أو عدّلها من الإعدادات، أو اختر رابطًا يدويًا من القائمة.",
                    "No stream matches your settings and the filters chosen below (\(mySettingsFilterSummary)). Change the filters below or in Settings, or pick a stream manually.")
            }
        } label: {
            HStack(spacing: 24) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 54, weight: .semibold))
                    .foregroundColor(.white)
                VStack(alignment: .leading, spacing: 8) {
                    Text(store.settings.playerPreference
                            == .externalInfuse
                         ? store.tr("إعداداتي — تشغيل في Infuse",
                                    "My Settings — Play in Infuse")
                         : store.tr("إعداداتي", "My Settings"))
                        .font(.system(size: 36, weight: .bold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                    Text(mySettingsFilterSummary)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                    // The matched link, below the filters.
                    if let matched {
                        Text(store.tr(
                            "الرابط المطابق: \(matched.stream.displayName) — \(matched.addonName)",
                            "Matching stream: \(matched.stream.displayName) — \(matched.addonName)"))
                            .font(.system(size: 25,
                                          weight: .semibold))
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                        badgeRow(matched.info.badges)
                    } else {
                        Text(store.tr(
                            "لا رابط مطابق حاليًا — اضغط للتفاصيل",
                            "No matching stream right now — press for details"))
                            .font(.system(size: 25,
                                          weight: .semibold))
                            .foregroundColor(.white.opacity(0.85))
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                    }
                }
                Spacer()
                Image(systemName: "play.fill")
                    .font(.system(size: 40, weight: .bold))
                    .foregroundColor(.black)
                    .frame(width: 88, height: 88)
                    .background(Circle().fill(Color.white))
            }
            .foregroundColor(.white)
            .padding(24)
            .frostedGlass(cornerRadius: 20)
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 20, scale: 1.02))
        .focused($focusedStreamID, equals: "my-settings")
        .accessibilityLabel(store.tr(
            "إعداداتي — تشغيل الرابط المطابق لفلاترك",
            "My Settings — play the stream matching your filters"))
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
    /// changes ONLY on press. Selected = snowy fill, focus =
    /// the single frosted snowy-glass ring (items 5/8).
    private var streamControls: some View {
        VStack(alignment: .leading, spacing: 16) {
            filterRow(title: store.tr("الترتيب", "Sort")) {
                filterChip(store.tr("إعداداتي", "My Settings"),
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
        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 999, scale: 1.05))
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
            // Every play path funnels through here (Play,
            // «إعداداتي», episode press, stream row,
            // comparison), so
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
                    hasPreviousEpisode: previousVideo != nil,
                    preferredSubtitleURL: effectiveSubtitle?.url
                        ?? selectedSubtitleURL,
                    preferredSubtitleTrackName:
                        effectiveSubtitle?.trackName)
            }
        }
    }

    /// Stream card, laid out exactly like Rakan's reference
    /// photo: coloured badges top-left (resolution, source,
    /// audio, channels), the ⚡/⌛ + «سيرفر 4K» line under
    /// them, Arabic-labelled detail lines right-aligned
    /// (الدقة/الجودة/الترميز، الصورة، الصوت/القنوات، الحجم،
    /// المنصة — technical values always English: 4K, REMUX,
    /// HEVC, Dolby Vision, DTS-HD MA, GB), and a bottom row
    /// with the add-on name left and ▶ right. Lines the
    /// add-on didn't state are omitted, as on the photo's
    /// second card. The focused card is the brighter
    /// blue-grey; the rest sit darker. Per-stream Infuse
    /// moved to a long-press context menu so the card can
    /// run full width like the photo.
    private func streamRow(_ ranked: RankedStream) -> some View {
        let stream = ranked.stream
        let info = ranked.info
        let isFocusedCard = focusedStreamID == ranked.id
        let lines = streamDetailLines(info)
        return Button {
            playStream(stream, addonName: ranked.addonName)
        } label: {
            VStack(alignment: .leading, spacing: 14) {
                streamCardBadges(info)
                Text(streamServerLine(ranked))
                    .font(.system(size: 30, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if lines.isEmpty {
                    // Nothing parsed: fall back to what the
                    // add-on sent so the row is never blank.
                    Text(stream.displayName)
                        .font(.system(size: 27))
                        .foregroundColor(.white.opacity(0.92))
                        .multilineTextAlignment(.trailing)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity,
                               alignment: .trailing)
                    if let description = stream.description,
                       !description.isEmpty {
                        Text(description)
                            .font(.system(size: 25))
                            .foregroundColor(.white.opacity(0.85))
                            .multilineTextAlignment(.trailing)
                            .lineLimit(4)
                            .frame(maxWidth: .infinity,
                                   alignment: .trailing)
                    }
                } else {
                    VStack(alignment: .trailing, spacing: 6) {
                        ForEach(lines, id: \.self) { line in
                            Text(line)
                                .font(.system(size: 27,
                                              weight: .medium))
                                .foregroundColor(
                                    .white.opacity(0.95))
                                .multilineTextAlignment(.trailing)
                                .lineLimit(2)
                                .minimumScaleFactor(0.85)
                        }
                    }
                    .frame(maxWidth: .infinity,
                           alignment: .trailing)
                }
                if let note = streamCardNote(stream) {
                    Text(note)
                        .font(.system(size: 24))
                        .foregroundColor(.white.opacity(0.85))
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity,
                               alignment: .trailing)
                }
                HStack(spacing: 12) {
                    Image(systemName: "triangle")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(Color(
                            red: 0.45, green: 0.80, blue: 1.0))
                        .frame(width: 44, height: 44)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.black.opacity(0.45)))
                    Text(ranked.addonName)
                        .font(.system(size: 27, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer()
                    Image(systemName: stream.isPlayable
                          || stream.isDebridResolvable
                          ? "play.fill" : "play.slash")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundColor(.white)
                }
                .padding(.top, 6)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 28,
                                 style: .continuous)
                    .fill(LinearGradient(
                        colors: isFocusedCard
                            ? [Color(red: 0.60, green: 0.71,
                                     blue: 0.82),
                               Color(red: 0.43, green: 0.57,
                                     blue: 0.72)]
                            : [Color(red: 0.33, green: 0.41,
                                     blue: 0.51),
                               Color(red: 0.23, green: 0.31,
                                     blue: 0.41)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing)))
            // Card geometry is fixed by the photo (badges and
            // add-on left, details and ▶ right) in both UI
            // languages; Arabic text still renders RTL inside.
            .environment(\.layoutDirection, .leftToRight)
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 28,
                                                scale: 1.015))
        .focused($focusedStreamID, equals: ranked.id)
        // Debrid rows stay focusable even without a provider so a
        // tap explains how to enable it instead of dead-ending.
        .disabled(!stream.isPlayable && !stream.isDebridResolvable)
        .contextMenu {
            // Per-stream external player, long-press (the old
            // side button broke the full-width card).
            Button {
                Task { @MainActor in
                    if let ready = await debridResolved(stream) {
                        await playInInfuse(ready)
                    }
                }
            } label: {
                Label(store.tr("تشغيل في Infuse", "Play in Infuse"),
                      systemImage: "arrow.up.forward.app.fill")
            }
            .disabled(!stream.isPlayable
                      && !stream.isDebridResolvable)
        }
        .accessibilityLabel(
            "\(stream.displayName) — \(ranked.addonName)")
    }

    /// «⚡ + سيرفر 4K» / «⌛ + سيرفر 4K»: ⚡ when the link is
    /// ready now (direct or stated cached), ⌛ when it still
    /// has to be fetched (torrent/Debrid or stated uncached).
    private func streamServerLine(_ ranked: RankedStream) -> String {
        let stream = ranked.stream
        let ready = (stream.isPlayable || ranked.info.isCachedHint)
            && !ranked.info.isUncachedHint
        let icon = ready ? "⚡" : "⌛"
        let quality = ranked.info.qualityLabel
        return store.tr(
            quality.isEmpty ? "\(icon) + سيرفر"
                            : "\(icon) + سيرفر \(quality)",
            quality.isEmpty ? "\(icon) + Server"
                            : "\(icon) + Server \(quality)")
    }

    /// Detail lines in the photo's exact order, Arabic labels
    /// with English technical values; unstated lines omitted.
    private func streamDetailLines(_ info: StreamInfo) -> [String] {
        // Isolate English values so bidi ordering inside the
        // Arabic line can't scramble "71.2 GB" / "Movies Anywhere".
        func en(_ value: String) -> String {
            "\u{2066}\(value)\u{2069}"
        }
        var lines: [String] = []
        var first: [String] = []
        if !info.qualityLabel.isEmpty {
            first.append(store.tr("الدقة: \(en(info.qualityLabel))",
                                  "Resolution: \(info.qualityLabel)"))
        }
        if !info.sourceLabel.isEmpty {
            first.append(store.tr("الجودة: \(en(info.sourceLabel))",
                                  "Quality: \(info.sourceLabel)"))
        }
        if !info.codecLabel.isEmpty {
            first.append(store.tr("الترميز: \(en(info.codecLabel))",
                                  "Codec: \(info.codecLabel)"))
        }
        if !first.isEmpty {
            lines.append("📦 " + first.joined(separator: " | "))
        }
        if info.hdr != .unknown {
            lines.append("🎞️ " + store.tr(
                "الصورة: \(en(info.hdr.label))",
                "Picture: \(info.hdr.label)"))
        }
        if !info.audioLabels.isEmpty || !info.audioChannels.isEmpty {
            var audio: [String] = []
            if !info.audioLabels.isEmpty {
                let formats = info.audioLabels.joined(separator: ", ")
                audio.append(store.tr("الصوت: \(en(formats))",
                                      "Audio: \(formats)"))
            }
            if !info.audioChannels.isEmpty {
                audio.append(store.tr(
                    "القنوات: \(en(info.audioChannels))",
                    "Channels: \(info.audioChannels)"))
            }
            lines.append("🔊 " + audio.joined(separator: " | "))
        }
        if let sizeGB = info.sizeGB {
            let size = String(format: "%.1f GB", sizeGB)
            lines.append("💾 " + store.tr("الحجم: \(en(size))",
                                         "Size: \(size)"))
        }
        if !info.platformLabel.isEmpty {
            lines.append("🧩 " + store.tr(
                "المنصة: \(en(info.platformLabel))",
                "Platform: \(info.platformLabel)"))
        }
        return lines
    }

    /// Only the states the photo can't express: a torrent with
    /// no Debrid provider, or a link that can't play at all.
    private func streamCardNote(_ stream: AddonStream) -> String? {
        if stream.isDebridResolvable,
           store.settings.debridProvider == .none {
            return store.tr(
                "رابط تورنت — فعّل Debrid من الإعدادات ← الحسابات عشان يشتغل",
                "Torrent stream — enable Debrid in Settings → Accounts to play it")
        }
        if !stream.isPlayable && !stream.isDebridResolvable {
            return store.tr(
                "رابط غير مباشر — غير قابل للتشغيل في Wamda",
                "No direct URL — not playable in Wamda")
        }
        return nil
    }

    /// Top-left pill badges in the photo's order and colours:
    /// resolution (red 4K), source (green REMUX), audio
    /// (cyan DTS-HD MA / blue Atmos), channels (dark 5.1).
    /// No HDR/codec/size badges — the photo keeps those in
    /// the detail lines only.
    private func streamCardBadges(_ info: StreamInfo) -> some View {
        HStack(spacing: 10) {
            if !info.qualityLabel.isEmpty {
                streamCardBadge(
                    info.qualityLabel,
                    fill: info.qualityRank == 4
                        ? Color(red: 0.85, green: 0.16, blue: 0.22)
                        : Color(red: 0.45, green: 0.30, blue: 0.75))
            }
            if !info.sourceLabel.isEmpty {
                streamCardBadge(
                    info.sourceLabel,
                    fill: info.sourceLabel == "REMUX"
                        ? Color(red: 0.13, green: 0.72, blue: 0.38)
                        : Color(red: 0.20, green: 0.45, blue: 0.50))
            }
            if !info.audioBadgeLabel.isEmpty {
                streamCardBadge(
                    info.audioBadgeLabel,
                    fill: info.audioBadgeLabel.hasPrefix("DTS")
                        ? Color(red: 0.10, green: 0.62, blue: 0.78)
                        : Color(red: 0.16, green: 0.36, blue: 0.92))
            }
            if !info.audioChannels.isEmpty {
                streamCardBadge(
                    info.audioChannels,
                    fill: Color(red: 0.10, green: 0.13, blue: 0.24),
                    bordered: true)
            }
            Spacer(minLength: 0)
        }
    }

    private func streamCardBadge(_ title: String, fill: Color,
                                 bordered: Bool = false)
        -> some View {
        Text(title)
            .font(.system(size: 23, weight: .bold))
            .foregroundColor(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Capsule().fill(fill))
            .overlay(
                Capsule().stroke(
                    bordered ? Color.white.opacity(0.55)
                             : Color.clear,
                    lineWidth: 1.5))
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

    // MARK: Loading

    @MainActor
    private func loadDetail() async {
        let client = store.addonClient
        // Arabic-preferring merged meta from ALL metadata add-ons
        // (same add-ons show Arabic in Stremio; first-answer was English).
        if let loaded = await client.bestMeta(
            addons: store.enabledAddons, type: preview.type,
            id: preview.id, preview: preview) {
            detail = loaded
            ratings = await RatingsService.ratings(for: loaded, store: store)
            Task {
                castMembers = await DiscoveryService.cast(for: loaded)
                castLoaded = true
            }
            Task {
                similarTitles = await DiscoveryService.similar(
                    for: loaded, store: store)
                similarLoaded = true
            }
        }
    }

    @MainActor
    private func loadStreams() async {
        // Capture the requested ID up front. Every result is
        // discarded if the selection has moved on since —
        // `.task(id:)` cancellation alone is not enough because
        // the client's per-add-on `try?` swallows cancellation
        // and still returns (partial/stale) groups, which used
        // to overwrite the new episode's streams.
        guard let requestedID = streamRequestID else {
            // Series with no episode selected/known yet: issue
            // no series-level request (see streamRequestID).
            streamGroups = []
            subtitles = []
            isLoadingStreams = false
            return
        }
        guard !store.enabledAddons.isEmpty else {
            pendingAutoPlayNext = false
            pendingStreamFocus = false
            isLoadingStreams = false
            return
        }
        isLoadingStreams = true
        // Previous episode's streams must not stay playable
        // (Play/bestStream) while this episode loads.
        streamGroups = []
        subtitles = []
        let client = store.addonClient
        let groups = await client.allStreams(
            addons: store.enabledAddons, type: preview.type,
            videoID: requestedID)
        guard !Task.isCancelled,
              streamRequestID == requestedID else { return }
        streamGroups = groups
        let fetchedSubtitles = await client.allSubtitles(
            addons: store.enabledAddons, type: preview.type,
            videoID: requestedID)
        guard !Task.isCancelled,
              streamRequestID == requestedID else { return }
        subtitles = fetchedSubtitles
        // Arabic availability from already-fetched subtitles first,
        // else cached add-on query (title + episode ids).
        if subtitles.contains(where: {
            DiscoveryService.isArabicLanguage($0.lang)
        }) {
            arabicSubtitles = true
        } else {
            var ids = [preview.id]
            if requestedID != preview.id { ids.append(requestedID) }
            let available = await DiscoveryService
                .arabicSubtitlesAvailable(
                    store: store, type: preview.type, videoIDs: ids)
            guard !Task.isCancelled,
                  streamRequestID == requestedID else { return }
            arabicSubtitles = available
        }
        isLoadingStreams = false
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


/// Items 5/8: THE single focus indicator for Detail and the
/// player. Frosted snowy glass: an ultra-thin material wash
/// with a snow-white edge and a soft white glow, plus a capped
/// scale. No orange/accent ring, no system white box
/// (focusEffectDisabled), and — critically — labels draw NO
/// focus ring of their own, so exactly one indicator can ever
/// be on screen. Defined here, shared with PlayerEngine.swift.
struct SnowyGlassFocusButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 18
    var scale: CGFloat = 1.04

    func makeBody(configuration: Configuration) -> some View {
        SnowyBody(configuration: configuration,
                  cornerRadius: cornerRadius, scale: scale)
    }

    private struct SnowyBody: View {
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration
        let cornerRadius: CGFloat
        let scale: CGFloat

        var body: some View {
            let shape = RoundedRectangle(
                cornerRadius: cornerRadius, style: .continuous)
            configuration.label
                .focusEffectDisabled()
                .background {
                    if isFocused {
                        shape.fill(.ultraThinMaterial)
                            .overlay(shape.fill(
                                Color.white.opacity(0.20)))
                    }
                }
                .overlay(
                    shape.stroke(
                        isFocused ? Color.white.opacity(0.95)
                                  : Color.clear,
                        lineWidth: 3))
                .shadow(color: isFocused
                            ? Color.white.opacity(0.35) : .clear,
                        radius: 18, y: 6)
                .scaleEffect(configuration.isPressed
                             ? 0.98
                             : (isFocused ? min(scale, 1.06) : 1))
                .animation(.easeOut(duration: 0.18),
                           value: isFocused)
                .animation(.easeOut(duration: 0.12),
                           value: configuration.isPressed)
        }
    }
}

/// Pass-through wrapper kept for existing call sites. It used
/// to draw its own accent ring + scale on top of the button
/// style — that was the second, competing focus indicator
/// (item 5). Now it draws nothing; the button style above is
/// the one and only cursor.
struct DetailFocusRing<Content: View>: View {
    let palette: ThemePalette
    var cornerRadius: CGFloat = 18
    var maxScale: CGFloat = 1.05
    @ViewBuilder var content: () -> Content

    var body: some View { content() }
}

/// Circular icon-only action label. Static frosted glass; the
/// primary (Play) button is a larger snow disc with a dark
/// glyph. Focus is drawn only by SnowyGlassFocusButtonStyle.
struct DetailIconLabel: View {
    let symbol: String
    let palette: ThemePalette
    let isPrimary: Bool
    let isActive: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: isPrimary ? 42 : 34,
                          weight: .semibold))
            .foregroundColor(isPrimary ? .black : .white)
            .frame(width: isPrimary ? 112 : 92,
                   height: isPrimary ? 112 : 92)
            .background(
                Circle().fill(isPrimary ? Color.white
                              : Color.white.opacity(
                                    isActive ? 0.30 : 0.14)))
            .overlay(
                Circle().stroke(Color.white.opacity(0.22),
                                lineWidth: 1))
    }
}

/// Pill label for secondary Detail buttons (compare/subtitles/
/// speed): static frosted glass, no focus drawing of its own.
struct DetailPillLabel: View {
    let title: String
    let symbol: String
    let palette: ThemePalette

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.system(size: 27, weight: .semibold))
            .foregroundColor(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 28)
            .frame(minWidth: 360, minHeight: 76)
            .background(
                Capsule().fill(Color.white.opacity(0.14)))
            .overlay(
                Capsule().stroke(Color.white.opacity(0.22),
                                 lineWidth: 1))
    }
}

/// Season/filter chip: selected = snow fill with dark text;
/// focus is only the button style's snowy ring (never a second
/// outline, never orange).
struct SeasonChipLabel: View {
    let title: String
    let isSelected: Bool
    let palette: ThemePalette

    var body: some View {
        Text(title)
            .font(.system(size: 28, weight: .semibold))
            .foregroundColor(isSelected ? .black : .white)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
            // Season/filter chips are never under 56 tall.
            .frame(minHeight: WamdaMetrics.chipMinHeight)
            .background(
                Capsule().fill(isSelected ? Color.white
                               : Color.white.opacity(0.14)))
            .overlay(
                Capsule().stroke(Color.white.opacity(0.22),
                                 lineWidth: 1))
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
