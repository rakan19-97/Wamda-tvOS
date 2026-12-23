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
    /// Uncached-debrid confirmation is bound to provider +
    /// torrent + file + episode: a bare hash let confirming
    /// one episode/file silently authorise adding another.
    @State private var pendingUncachedKey: String?
    // Default = the add-ons' own order; onAppear replaces this
    // with the saved setting (itself migrated to addonOrder).
    @State private var sortOrder: StreamSortOrder = .addonOrder
    @State private var sortOrderLoaded = false
    @State private var qualityFilter: Int? = nil   // qualityRank
    @State private var hdrFilter: HDRKind? = nil
    @State private var remuxOnlyFilter = false
    @State private var filtersLoaded = false
    /// True once the user taps a filter chip on THIS title:
    /// global «جودة المحتوى» changes then stop overriding the
    /// per-title choice (and only this title is affected).
    @State private var filtersOverridden = false
    /// Filtered+sorted streams and the auto picks, cached:
    /// bestStream/mySettingsStream/displayedStreams used to
    /// re-scan and re-sort every stream on every render pass
    /// (focus moves included).
    @State private var cachedDisplayed: [RankedStream] = []
    @State private var cachedBest: RankedStream?
    @State private var cachedMySettings: RankedStream?
    /// Parsed+scored streams, computed once per stream load /
    /// settings change. `rankedStreams` used to re-parse every
    /// stream's name/title/description on EVERY render pass
    /// (focus moves included) — the detail page's main lag.
    @State private var cachedRanked: [RankedStream] = []
    @State private var rankedSignature = ""
    /// Detail/streams failure + retry (a failed load used to
    /// leave a silent preview-only page with no way back).
    @State private var detailFailed = false
    @State private var detailRetryToken = 0
    @State private var streamsFailed = false
    @State private var streamDiagnostics = ""
    @State private var streamsRetryToken = 0
    /// Cached default episode (in-progress / first unwatched):
    /// computing it scans progress aliases for every episode,
    /// far too heavy to redo on each render via activeVideoID.
    @State private var defaultVideoID: String?
    @State private var ratings: [TitleRating] = []
    @State private var trailerPreviewActive = false
    @State private var trailerFocusTask: Task<Void, Never>?
    /// Generation tokens + cancellable handles for every
    /// unstructured task this page spawns. A completion whose
    /// generation/profile/episode no longer matches is
    /// discarded instead of writing stale state (ratings,
    /// subtitles, speed, trailer, playback) over the new one.
    @State private var detailGeneration = 0
    @State private var streamsGeneration = 0
    @State private var playGeneration = 0
    @State private var trailerGeneration = 0
    @State private var speedGeneration = 0
    @State private var playTask: Task<Void, Never>?
    @State private var trailerSearchTask: Task<Void, Never>?
    @State private var speedTask: Task<Void, Never>?
    @State private var extrasTasks: [Task<Void, Never>] = []
    @State private var subtitleTask: Task<Void, Never>?
    /// Double-press guard: one play attempt at a time across
    /// Play / episode / stream row / «إعداداتي» / comparison.
    @State private var playInFlight = false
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
    /// Memory key the current selection was restored for, so
    /// a late detail load cannot overwrite a choice the user
    /// already made for the same episode.
    @State private var subtitleRestoredKey: String?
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

    /// A trailer that can actually play in-app: a direct media
    /// URL, not a YouTube watch page wearing an https URL
    /// (isPlayable alone accepted those, and the player then
    /// failed on an HTML page). Best stated quality wins.
    static func isDirectTrailer(_ stream: AddonStream) -> Bool {
        guard stream.isPlayable, let urlString = stream.url,
              let url = URL(string: urlString),
              let host = url.host?.lowercased() else { return false }
        if host.contains("youtube.") || host == "youtu.be"
            || host.contains("vimeo.com") {
            return false
        }
        let path = url.path.lowercased()
        if path.hasSuffix(".html") || path.hasSuffix(".htm") {
            return false
        }
        return true
    }

    /// Direct-URL trailer from add-on meta, if any.
    private var directTrailer: AddonStream? {
        detail?.trailerStreams?
            .filter(Self.isDirectTrailer)
            .max {
                StreamParser.parse($0).qualityRank
                    < StreamParser.parse($1).qualityRank
            }
    }
    /// YouTube-only trailer id (no direct playback route in-app).
    private var youtubeTrailerID: String? {
        detail?.trailerStreams?.first { $0.ytId != nil }?.ytId
    }
    private var hasTrailer: Bool {
        directTrailer != nil || youtubeTrailerID != nil
    }

    private var rankedStreams: [RankedStream] { cachedRanked }

    /// Recompute the parsed/scored cache when the groups or a
    /// ranking-relevant setting changed (called on stream
    /// arrival and on appear after returning from Settings).
    private func refreshRankedCache(force: Bool = false) {
        let settings = store.settings
        // Identity, not just counts: a same-count replacement
        // set (retry / settings return) used to keep stale
        // scores, and several ranking settings were missing.
        let signature = [
            streamGroups.map { group in
                group.addon.id + ":"
                    + group.streams.map(\.id)
                        .joined(separator: ",")
            }.joined(separator: ";"),
            "\(settings.preferredQuality)",
            "\(settings.preferRemuxStreams)",
            "\(settings.preferDolbyVision)",
            "\(settings.preferredAudioCodec)",
            settings.preferredAudioLanguage,
            "\(settings.maxStreamSizeGB)",
            "\(settings.playerPreference)",
            "\(settings.autoPreferredHDR)",
            "\(settings.debridProvider)",
            "\(settings.debridAutoResolve)",
            "\(settings.autoOnly4KRemux)",
            "\(settings.autoMinQualityRank)",
            "\(settings.autoMaxQualityRank)",
            "\(settings.autoExcludeLowQuality)",
            "\(settings.routeProfile7ToInfuse)",
            store.activeProfileID,
        ].joined(separator: "|")
        if force || signature != rankedSignature {
            rankedSignature = signature
            // RankedStream.id is addonID|stream.id and stream
            // ids omit proxy headers, so header variants of one
            // URL collided: duplicate ForEach ids and a focus
            // state matching two rows (dual cursor). Keep the
            // first of each id.
            var seenIDs = Set<String>()
            cachedRanked = StreamRanker.rank(
                groups: streamGroups, settings: settings)
                .filter { seenIDs.insert($0.id).inserted }
        }
        refreshDisplayedCache()
    }

    /// Recompute displayed/best/«إعداداتي» once per change
    /// instead of per render.
    private func refreshDisplayedCache() {
        cachedDisplayed = StreamRanker.sorted(
            rankedStreams.filter(passesChipFilters),
            order: sortOrder)
        cachedBest = computeBestStream()
        cachedMySettings = computeMySettingsStream()
    }

    /// The on-page filter chips (quality / HDR / remux-only).
    /// Play, episode press, «إعداداتي» and the list all obey
    /// the same predicate — Play used to ignore the chips.
    private func passesChipFilters(_ ranked: RankedStream) -> Bool {
        if let qualityFilter,
           ranked.info.qualityRank != qualityFilter {
            return false
        }
        if let hdrFilter {
            // HDR10+ streams carry an HDR10 base layer, so an
            // HDR10 filter must not hide them; every other
            // chip is exact (unknown HDR never passes a chip).
            let matches = hdrFilter == .hdr10
                ? (ranked.info.hdr == .hdr10
                   || ranked.info.hdr == .hdr10Plus)
                : ranked.info.hdr == hdrFilter
            if !matches { return false }
        }
        if remuxOnlyFilter, !ranked.info.isRemux {
            return false
        }
        return true
    }

    private var displayedStreams: [RankedStream] {
        cachedDisplayed
    }

    private var bestStream: RankedStream? { cachedBest }

    private func computeBestStream() -> RankedStream? {
        // Server memory: if last chosen signature is available again
        // and passes auto + chip filters, prefer it (auto-restore).
        if let memory = store.serverMemory(metaID: preview.id),
           !memory.signature.isEmpty {
            let remembered = rankedStreams.filter { ranked in
                StreamRanker.isAutoCandidate(
                    stream: ranked.stream, settings: store.settings)
                    && passesChipFilters(ranked)
                    && (ranked.signature == memory.signature
                        || StreamRanker.signature(
                            addonName: ranked.addonID,
                            info: ranked.info)
                            == memory.signature)
                    && StreamRanker.passesAutoFilters(
                        info: ranked.info, settings: store.settings)
            }.enumerated().max {
                ($0.element.score, -$0.offset)
                    < ($1.element.score, -$1.offset)
            }?.element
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
                        && passesChipFilters(ranked)
                        && ranked.info.qualityLabel == parts[1]
                        && (parts[3].isEmpty
                            || ranked.info.hdr.rawValue == parts[3])
                        && StreamRanker.passesAutoFilters(
                            info: ranked.info, settings: store.settings)
                }.enumerated().max {
                    ($0.element.score, -$0.offset)
                        < ($1.element.score, -$1.offset)
                }?.element
                if let sameQuality { return sameQuality }
            }
        }
        // Best auto candidate that also passes the chip
        // filters, earliest in add-on order on ties.
        return rankedStreams.filter { ranked in
            StreamRanker.isAutoCandidate(
                stream: ranked.stream, settings: store.settings)
                && passesChipFilters(ranked)
                && StreamRanker.passesAutoFilters(
                    info: ranked.info, settings: store.settings)
        }.enumerated().max {
            ($0.element.score, -$0.offset)
                < ($1.element.score, -$1.offset)
        }?.element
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
        // follows focus into the list). Guarded: an episode/
        // profile change inside the delay cancels the yank.
        let episodeID = activeVideoID
        let profileID = store.activeProfileID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard episodeID == activeVideoID,
                  profileID == store.activeProfileID else {
                return
            }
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
        guard let candidate = bestStream
                ?? displayedStreams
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
        speedGeneration += 1
        let generation = speedGeneration
        let episodeID = activeVideoID
        let profileID = store.activeProfileID
        speedTask?.cancel()
        speedTask = Task { @MainActor in
            let result = await NetworkSpeedTester.measure(
                url: url, headers: candidate.stream.requestHeaders)
            guard generation == speedGeneration,
                  episodeID == activeVideoID,
                  profileID == store.activeProfileID else {
                return
            }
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

    /// Detail fields, but an Arabic preview name/genres are
    /// not overwritten by an English detail answer when the
    /// UI is Arabic (description already preferred Arabic;
    /// title/genres were not).
    private var meta: MetaPreview {
        guard var merged = detail?.asPreview else {
            return preview
        }
        if store.settings.language == .arabic {
            if !Self.containsArabic(merged.name),
               Self.containsArabic(preview.name) {
                merged.name = preview.name
            }
            let detailGenres = merged.genres ?? []
            let previewGenres = preview.genres ?? []
            if !detailGenres.contains(where: Self.containsArabic),
               previewGenres.contains(where: Self.containsArabic) {
                merged.genres = previewGenres
            }
            if merged.description == nil {
                merged.description = preview.description
            }
        }
        if merged.poster == nil { merged.poster = preview.poster }
        if merged.background == nil {
            merged.background = preview.background
        }
        if merged.runtime == nil {
            merged.runtime = preview.runtime
        }
        if merged.certification == nil {
            merged.certification = preview.certification
        }
        return merged
    }

    /// Detail artwork defaults to maximum quality (TMDB original /
    /// largest CDN variant), decoded at display size. The Layout
    /// setting can turn this off to follow poster quality instead.
    private var detailQuality: PosterQuality? {
        store.settings.detailArtworkMaxQuality ? .uhd4k : nil
    }
    private var videos: [MetaVideo] { detail?.videos ?? [] }
    private var isSeries: Bool { !videos.isEmpty }

    /// Every local key one episode's progress/watched state
    /// may be stored under: the add-on video id, the IMDb-form
    /// request id, and the Trakt-canonical id. Reading only
    /// `video.id` showed no progress (or another episode's)
    /// whenever Trakt/Infuse had written under the canonical
    /// form and the metadata add-on keyed videos differently.
    private func episodeKeys(_ video: MetaVideo) -> [String] {
        var keys = [video.id]
        let requestID = video.streamRequestID(
            imdbID: detail?.resolvedIMDbID
                ?? preview.resolvedIMDbID)
        if !keys.contains(requestID) { keys.append(requestID) }
        if let canonical = TraktIdentity.parse(
            videoID: requestID, metaID: preview.id,
            type: preview.type)?.localVideoID,
           !keys.contains(canonical) {
            keys.append(canonical)
        }
        return keys
    }

    private func episodeProgress(_ video: MetaVideo) -> Double {
        // Furthest position across identity aliases: returning
        // the FIRST alias let a stale 20% under the add-on id
        // shadow a 90% Trakt-canonical position (wrong resume
        // and wrong default episode).
        var best = 0.0
        for key in episodeKeys(video) {
            if let value = store.activeProfile.progress[key],
               value.isFinite {
                best = max(best, min(max(value, 0), 1))
            }
        }
        return best
    }

    /// Movie identity aliases (preview id + Trakt canonical).
    private var movieKeys: [String] {
        var keys = [preview.id]
        if let canonical = TraktIdentity.parse(
            videoID: preview.id, metaID: preview.id,
            type: preview.type)?.localVideoID,
           !keys.contains(canonical) {
            keys.append(canonical)
        }
        return keys
    }

    private func movieProgress() -> Double {
        var best = 0.0
        for key in movieKeys {
            if let value = store.activeProfile.progress[key],
               value.isFinite {
                best = max(best, min(max(value, 0), 1))
            }
        }
        return best
    }

    private func isEpisodeWatched(_ video: MetaVideo) -> Bool {
        episodeKeys(video).contains {
            store.isWatched(videoID: $0)
        }
    }

    private func toggleEpisodeWatched(_ video: MetaVideo) {
        if isEpisodeWatched(video) {
            // Clear every alias, or the mark resurrects from
            // the canonical key on the next render.
            for key in episodeKeys(video)
            where store.isWatched(videoID: key) {
                store.setWatched(
                    videoID: key, watched: false,
                    metaID: preview.id, type: preview.type)
            }
        } else {
            store.setWatched(
                videoID: video.id, watched: true,
                metaID: preview.id, type: preview.type)
        }
        refreshDefaultEpisode()
    }

    /// Default episode: the one in progress, else the first
    /// unwatched, else the first — in broadcast order, across
    /// seasons (opening a show mid-season-2 used to default
    /// to S1E1 and load its streams/subtitles).
    private var defaultVideo: MetaVideo? {
        let regular = videos.filter { ($0.season ?? 1) >= 1 }
        let pool = regular.isEmpty ? videos : regular
        if let inProgress = pool.first(where: {
            let progress = episodeProgress($0)
            return progress > 0 && progress < 0.95
                && !isEpisodeWatched($0)
        }) {
            return inProgress
        }
        return pool.first { !isEpisodeWatched($0) } ?? pool.first
    }

    private func refreshDefaultEpisode() {
        defaultVideoID = defaultVideo?.id
    }

    /// Local identity of the active item: selected episode,
    /// else the default episode, else the item itself.
    private var activeVideoID: String {
        selectedVideoID ?? defaultVideoID
            ?? videos.first?.id ?? preview.id
    }

    private var activeVideo: MetaVideo? {
        videos.first { $0.id == activeVideoID }
    }

    private var activeWatched: Bool {
        if let activeVideo { return isEpisodeWatched(activeVideo) }
        return movieKeys.contains {
            store.isWatched(videoID: $0)
        }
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
        let isEpisodic = AddonResource.canonicalType(
                preview.type) == "series"
            || AddonResource.canonicalType(
                detail?.type ?? "") == "series"
            || !videos.isEmpty
        if isEpisodic { return nil }
        // Movies: stream add-ons key by IMDb tt… even when
        // the catalog/meta ID is tmdb:/etc. Episodes already
        // converted above; movies used to send the raw
        // catalog ID and every tt-only add-on answered empty.
        return detail?.resolvedIMDbID
            ?? preview.resolvedIMDbID ?? preview.id
    }

    /// Canonical type for stream/subtitle requests: tv/show/
    /// tvshow -> series, film -> movie (detail wins over
    /// preview, as before).
    private var canonicalStreamType: String {
        AddonResource.canonicalType(detail?.type ?? preview.type)
    }

    /// Candidate stream IDs in try order: primary request ID,
    /// then preview/detail/active-video IDs, deduped. Stream
    /// add-ons key by different forms (tt… vs tmdb:… vs the
    /// raw episode id); alternates are tried sequentially
    /// only while no playable/debrid stream has arrived.
    private var candidateStreamIDs: [String] {
        var ids: [String] = []
        for candidate in [streamRequestID, preview.id,
                          detail?.id, activeVideo?.id] {
            guard let candidate else { continue }
            let trimmed = candidate.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !ids.contains(trimmed) {
                ids.append(trimmed)
            }
        }
        return ids
    }

    /// The other ID form (catalog/meta ID vs IMDb ID), tried
    /// only when the primary form returns no usable streams.
    private var alternateStreamRequestID: String? {
        candidateStreamIDs.dropFirst().first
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
        playback = nil
        playInFlight = false
        selectEpisode(video)
        // Set AFTER selectEpisode, which clears stale intents.
        pendingAutoPlayNext = true
    }

    /// Single episode-switch path: per-episode state that must
    /// not leak into the next episode is reset here (the
    /// previous episode's subtitle file, Arabic-subtitle flag,
    /// notes and speed result used to carry over).
    private func selectEpisode(_ video: MetaVideo) {
        let changed = video.id != activeVideoID
        selectedVideoID = video.id
        if let season = video.season,
           seasons.contains(season) {
            selectedSeason = season
        }
        guard changed else { return }
        // Intents belong to the press that created them: a
        // season-chip/manual switch must not inherit a pending
        // auto-play/focus from the previous episode, and
        // per-episode notes/confirmations must not leak.
        pendingAutoPlayNext = false
        pendingStreamFocus = false
        focusedStreamID = nil
        pendingUncachedKey = nil
        debridStatus = nil
        externalPlayerMessage = nil
        streamsFailed = false
        speedGeneration += 1
        speedTask?.cancel()
        speedTesting = false
        arabicSubtitles = nil
        actionNote = nil
        mySettingsNote = nil
        speedTestText = nil
        restoreSubtitleChoice()
    }

    /// Subtitle-file memory is per EPISODE (files are
    /// episode-specific); the remembered subtitle LANGUAGE
    /// stays per show in server memory.
    private var subtitleMemoryKey: String {
        isSeries ? preview.id + "|" + activeVideoID : preview.id
    }

    private func restoreSubtitleChoice() {
        let key = subtitleMemoryKey
        guard subtitleRestoredKey != key else { return }
        subtitleRestoredKey = key
        selectedSubtitleURL = store
            .serverMemory(metaID: key)?.subtitleURL
    }

    // MARK: Global stream filters
    //
    // Quality/HDR/remux chips persist across titles (they used
    // to reset on every detail page); sort already lives in
    // Settings and is written back on change below.

    private func loadGlobalFilters() {
        // Global default from Settings > جودة المحتوى; chips
        // below are a per-title override for this page only.
        // Re-applied on appear/settings change until the user
        // overrides on this title (previously read once, so a
        // global change never reached an already-open page).
        guard !filtersOverridden else { return }
        let rank = store.settings.contentQualityRank
        qualityFilter = (1...4).contains(rank) ? rank : nil
        hdrFilter = HDRKind(rawValue: store.settings.contentHDRFilter)
        remuxOnlyFilter = store.settings.contentRemuxOnly
        refreshDisplayedCache()
    }
    /// Chip tap: per-title override only; never writes the
    /// global setting, so it cannot leak to other titles.
    private func saveGlobalFilters() {
        filtersOverridden = true
        refreshDisplayedCache()
    }

    /// Shown when no metadata add-on answered: the preview
    /// still renders, but episodes/cast/ratings need a retry
    /// instead of a silent dead page.
    private var detailRetryBanner: some View {
        HStack(spacing: 24) {
            Text(store.tr(
                "ما قدرنا نجلب تفاصيل هذا العنوان من إضافاتك (الحلقات/الطاقم/التقييمات).",
                "Could not load this title's details from your add-ons (episodes/cast/ratings)."))
                .font(.system(size: 27))
                .foregroundColor(.white)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                detailFailed = false
                detailRetryToken += 1
            } label: {
                DetailPillLabel(
                    title: store.tr("إعادة المحاولة", "Retry"),
                    symbol: "arrow.clockwise",
                    palette: store.palette)
            }
            .buttonStyle(SnowyGlassFocusButtonStyle(
                cornerRadius: 38, scale: 1.04))
        }
        .padding(24)
        .frostedGlass(cornerRadius: 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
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
                    if detailFailed { detailRetryBanner }
                    if isSeries { episodesSection(proxy) }
                    // Full cast (the header row is only the
                    // first 8 circles; this section existed but
                    // was never placed on the page).
                    if !castMembers.isEmpty { castSection }
                    // Manual quality filter restored directly
                    // under cast, in the app's glass theme.
                    streamControls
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
                playStream(ranked.stream, addonName: ranked.addonName, addonID: ranked.addonID)
            }
            .environmentObject(store)
        }
        .task {
            // Automatic Trakt pull when opening a title (debounced).
            await store.trakt.pullSync()
        }
        .onAppear {
            // Hide RootView's clock on the title page, from
            // ANY entry route (Root/Home/Browse destinations,
            // similar titles, person works). Posted by the
            // page itself so no destination can bypass it;
            // RootView counts, so stacked detail pages keep
            // it hidden until the last one leaves.
            NotificationCenter.default.post(
                name: .wamdaDetailPageAppeared, object: nil)
            CrashBreadcrumb.mark("detail:appear")
            // Land focus on Play once the hierarchy exists
            // (first appearance only, so returning from the
            // player does not yank focus back).
            if !didSetInitialFocus {
                didSetInitialFocus = true
                DispatchQueue.main.async { focusedAction = .play }
            }
            // Sort is global (chip writes Settings), so a
            // change made in Settings reaches this page on
            // return instead of the first-appear snapshot.
            sortOrderLoaded = true
            sortOrder = store.settings.streamSortOrder
            filtersLoaded = true
            loadGlobalFilters()
            refreshRankedCache()
            refreshDefaultEpisode()
            if !subtitleChoiceLoaded {
                subtitleChoiceLoaded = true
                restoreSubtitleChoice()
            }
        }
        .onChange(of: focusedAction) { _, action in
            // One focus owner at a time: returning to the action
            // row clears any stale stream-list focus target.
            if action != nil { focusedStreamID = nil }
        }
        .onChange(of: focusedStreamID) { _, streamID in
            // Symmetric: focus entering the stream list clears
            // the action-row target (dual-cursor guard).
            if streamID != nil { focusedAction = nil }
        }
        .onChange(of: store.settings) { _, _ in
            // Global filter/ranking/trailer changes apply to
            // the open page; a per-title chip override stands.
            loadGlobalFilters()
            refreshRankedCache()
            if store.settings.trailerPreviewDelay.seconds == nil {
                stopTrailerPreview()
            }
        }
        .onChange(of: store.activeProfileID) { _, _ in
            // Profile switch under an open page: nothing from
            // the previous profile (intents, confirmations,
            // subtitle choice, in-flight play) may carry over.
            playGeneration += 1
            playTask?.cancel()
            playInFlight = false
            trailerGeneration += 1
            trailerSearchTask?.cancel()
            speedGeneration += 1
            speedTask?.cancel()
            speedTesting = false
            pendingAutoPlayNext = false
            pendingStreamFocus = false
            pendingUncachedKey = nil
            debridStatus = nil
            subtitleRestoredKey = nil
            restoreSubtitleChoice()
            refreshDefaultEpisode()
            refreshRankedCache(force: true)
            stopTrailerPreview()
        }
        .onDisappear {
            NotificationCenter.default.post(
                name: .wamdaDetailPageDisappeared, object: nil)
            stopTrailerPreview()
            // Cancel every unstructured task; generation bumps
            // make any completion that still lands a no-op.
            detailGeneration += 1
            streamsGeneration += 1
            playGeneration += 1
            trailerGeneration += 1
            speedGeneration += 1
            playTask?.cancel()
            trailerSearchTask?.cancel()
            speedTask?.cancel()
            subtitleTask?.cancel()
            extrasTasks.forEach { $0.cancel() }
            extrasTasks = []
            playInFlight = false
            pendingAutoPlayNext = false
            pendingStreamFocus = false
        }
        .onChange(of: playback) { _, newValue in
            if newValue != nil {
                stopTrailerPreview()
            } else {
                // Player dismissed: next press may play again,
                // and watched/progress/default refresh.
                playInFlight = false
                refreshDefaultEpisode()
            }
        }
        .task(id: detailRetryToken) { await loadDetail() }
        // Keyed on the request ID, not the local video ID: a
        // series issues no request at all until an episode is
        // known (nil), and switching episode cancels/restarts.
        // The retry token lets the streams retry button re-run
        // the same episode's load.
        .task(id: "\(canonicalStreamType)|\(streamRequestID ?? "-")|\(streamsRetryToken)|\(store.activeProfileID)") {
            await loadStreams()
        }
    }

    /// Detail artwork as a full-screen background (both layouts),
    /// scrimmed into the theme background so text stays readable.
    /// Hit-testing off: artwork/gradient/preview must never sit in
    /// the focus path or swallow remote presses.
    private var detailBackdrop: some View {
        ZStack {
            Color.black
            // Banner: the WHOLE artwork, uncropped (.fit —
            // .fill was cropping it to the screen), at the
            // highest quality the source offers regardless of
            // the poster-quality/detail toggles.
            PosterImage(urlString: meta.background ?? meta.poster,
                        title: meta.name, kind: .backdrop,
                        fallbackURLString: meta.poster,
                        qualityOverride: .uhd4k,
                        maxPixelSize: 3840,
                        contentMode: .fit)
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
            // Poster: whole and uncropped, quality follows the
            // poster-quality setting again (the forced detail
            // max-quality + .fill crop was the regression).
            PosterImage(urlString: meta.poster, title: meta.name,
                        fallbackURLString: meta.background,
                        maxPixelSize: posterWidth * 2,
                        contentMode: .fit)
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
        // The rating beside this line is metaLineRating
        // (IMDb/TMDB-labelled, toggle-respecting).
        return parts.joined(separator: "  •  ")
    }

    /// Meta-line rating, only while the ratings row has not
    /// loaded. The old yellow IMDb star ignored the
    /// hide-IMDb setting, duplicated the IMDb box once
    /// ratings arrived, and — for tmdb:-keyed previews, whose
    /// `imdbRating` field actually carries the TMDB vote —
    /// labelled a TMDB score as IMDb. Now: IMDb only from
    /// loaded detail with IMDb enabled; a tmdb: preview score
    /// is labelled TMDB and follows the TMDB toggle.
    private var metaLineRating: (label: String, value: String)? {
        guard ratings.isEmpty else { return nil }
        if let rating = detail?.imdbRating,
           store.settings.showIMDbRating,
           rating.value > 0, rating.value <= 10 {
            return ("IMDb", String(format: "%.1f", rating.value))
        }
        if detail == nil, preview.id.hasPrefix("tmdb:"),
           store.settings.showTMDBRating,
           let rating = preview.imdbRating,
           rating.value > 0, rating.value <= 10 {
            return ("TMDB", String(format: "%.1f", rating.value))
        }
        return nil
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

            if !metaLine.isEmpty || metaLineRating != nil {
                HStack(spacing: 18) {
                    if !metaLine.isEmpty {
                        Text(metaLine)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    if let metaLineRating {
                        if metaLineRating.label == "IMDb" {
                            IMDbStarRating(
                                text: metaLineRating.value,
                                size: 29)
                        } else {
                            Text("TMDB \(metaLineRating.value)")
                                .foregroundColor(Color(
                                    red: 0.05, green: 0.71,
                                    blue: 0.85))
                        }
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
                                   addonName: best.addonName, addonID: best.addonID)
                    } else if isLoadingStreams {
                        actionNote = store.tr(
                            "جارٍ جلب الروابط من إضافاتك… جرّب بعد لحظات، أو افتح «المصدر» لمتابعة الروابط أول ما توصل.",
                            "Loading streams from your add-ons… try again in a moment, or open Source to watch them arrive.")
                    } else {
                        withAnimation {
                            proxy.scrollTo("streams", anchor: .top)
                        }
                        if !focusStreamList(allowPending: false) {
                            actionNote = streamGroups.isEmpty
                                ? store.tr(
                                    "ما في رابط جاهز للتشغيل التلقائي حاليًا، ولا رابط قابل للتشغيل في قائمة المصادر.",
                                    "No stream is ready for auto-play right now, and no playable stream is in the source list.")
                                : store.tr(
                                    "ما في رابط يطابق فلاترك الحالية (\(mySettingsFilterSummary)). غيّر الفلاتر في قائمة المصادر أو اختر رابطًا يدويًا.",
                                    "No stream matches your current filters (\(mySettingsFilterSummary)). Change the filters in the source list or pick a stream manually.")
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
                    if let activeVideo {
                        toggleEpisodeWatched(activeVideo)
                    } else if activeWatched {
                        for key in movieKeys
                        where store.isWatched(videoID: key) {
                            store.setWatched(
                                videoID: key, watched: false,
                                metaID: preview.id,
                                type: preview.type)
                        }
                    } else {
                        store.setWatched(
                            videoID: preview.id, watched: true,
                            metaID: preview.id, type: preview.type)
                    }
                } label: {
                    DetailIconLabel(
                        symbol: activeWatched
                            ? "eye.fill" : "eye.slash",
                        palette: store.palette,
                        isPrimary: false,
                        isActive: activeWatched)
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 56, scale: 1.05))
                .focused($focusedAction, equals: .watched)
                .accessibilityLabel(
                    activeWatched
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
    /// instead of the button vanishing or doing nothing — and
    /// NEVER redirect out to YouTube (Rakan's rule).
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
            if focused == .trailer {
                scheduleTrailerPreview()
            } else {
                stopTrailerPreview()
            }
        }
        // Trailer metadata arriving while focus already rests
        // on the button must still start the preview.
        .onChange(of: directTrailer?.url) { _, _ in
            if focusedAction == .trailer {
                scheduleTrailerPreview()
            } else if trailerPreviewActive {
                stopTrailerPreview()
            }
        }
    }

    /// The trailer plays IN-APP only, never by redirecting
    /// out (Rakan's rule: no YouTube app / link, ever).
    /// Route order: (1) direct stream from this add-on's
    /// meta, (2) direct stream from any other add-on
    /// (TrailerService checks them before TMDB), both played
    /// fullscreen in Wamda's own player. (3) If the sole
    /// trailer anywhere is a YouTube id, it cannot play
    /// in-app (tvOS has no WebKit/WKWebView embed, and
    /// extracting the stream would break YouTube's terms),
    /// so the page says so in Arabic and stays put.
    private func scheduleTrailerPreview() {
        trailerFocusTask?.cancel()
        guard let delay = store.settings
                .trailerPreviewDelay.seconds,
              directTrailer != nil, playback == nil else {
            return
        }
        trailerFocusTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled,
                  focusedAction == .trailer,
                  playback == nil else { return }
            withAnimation { trailerPreviewActive = true }
        }
    }

    private func playTrailerInApp() {
        guard store.kidsAllows(meta) else {
            actionNote = store.tr(
                "هذا العنوان غير متاح في ملف الأطفال.",
                "This title is not available in the kids profile.")
            return
        }
        // Double-press / already-playing guard.
        guard playback == nil, trailerSearchTask == nil
        else { return }
        if let trailer = directTrailer {
            presentTrailer(trailer)
            return
        }
        actionNote = store.tr(
            "جارٍ البحث عن إعلان يشتغل داخل التطبيق عند إضافاتك…",
            "Looking for a trailer that plays in-app from your add-ons…")
        trailerGeneration += 1
        let generation = trailerGeneration
        let profileID = store.activeProfileID
        trailerSearchTask = Task { @MainActor in
            defer {
                if generation == trailerGeneration {
                    trailerSearchTask = nil
                }
            }
            let info = await TrailerService
                .trailer(for: preview, store: store)
            guard generation == trailerGeneration,
                  profileID == store.activeProfileID,
                  playback == nil else { return }
            if let found = info?.directStream,
               Self.isDirectTrailer(found) {
                actionNote = nil
                presentTrailer(found)
            } else if info?.youtubeID != nil
                        || youtubeTrailerID != nil {
                // YouTube-only: honest note, NO redirect out
                // to the YouTube app or a watch link, ever.
                actionNote = store.tr(
                    "هذا الإعلان متوفر على يوتيوب فقط، ولا يمكن تشغيله داخل التطبيق.",
                    "This trailer is only available on YouTube and cannot play inside the app.")
            } else {
                actionNote = store.tr(
                    "ما لقينا إعلانًا لهذا العمل عند إضافاتك ولا TMDB.",
                    "No trailer found from your add-ons or TMDB.")
            }
        }
    }

    private func presentTrailer(_ stream: AddonStream) {
        guard playback == nil else { return }
        stopTrailerPreview()
        playback = PlaybackRequest(
            stream: stream,
            title: meta.name + store.tr(" — الإعلان",
                                        " — Trailer"),
            type: preview.type,
            videoID: preview.id + "-trailer",
            metaID: preview.id, poster: meta.poster,
            isTrailer: true)
    }

    private func stopTrailerPreview() {
        trailerFocusTask?.cancel()
        trailerFocusTask = nil
        if trailerPreviewActive {
            withAnimation { trailerPreviewActive = false }
        }
    }

    // MARK: Episodes

    /// All seasons including Season 0 specials (previously
    /// hidden whenever a regular season existed, making
    /// specials unreachable). The DEFAULT season/episode
    /// still prefers regular seasons (see activeSeason).
    private var seasons: [Int] {
        Array(Set(videos.map { $0.season ?? 1 })).filter { $0 >= 1 }.sorted()
    }

    private var activeSeason: Int {
        if let selectedSeason, seasons.contains(selectedSeason) {
            return selectedSeason
        }
        if let season = videos.first(
            where: { $0.id == defaultVideoID })?.season,
           seasons.contains(season) {
            return season
        }
        return seasons.first { $0 >= 1 } ?? seasons.first ?? 1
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
                                ($0.season ?? 1) == season
                            }) {
                                // videos are broadcast-sorted
                                // on load, so this is E1.
                                selectEpisode(first)
                            }
                        } label: {
                            SeasonChipLabel(
                                title: season == 0
                                    ? store.tr("حلقات خاصة",
                                               "Specials")
                                    : store.tr("الموسم \(season)",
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
            // Finale badges precomputed once for the season —
            // per-card computation rescanned every episode of
            // the show on every render pass.
            let finaleByVideoID = finaleBadges()
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top,
                           spacing: WamdaMetrics.itemSpacing) {
                    ForEach(seasonVideos) { video in
                        episodeCard(
                            video, proxy: proxy,
                            finale: finaleByVideoID[video.id])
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

    /// Season/series finale label per video id, computed in
    /// one pass over the (broadcast-sorted) episode list.
    private func finaleBadges() -> [String: String] {
        var lastBySeason: [Int: MetaVideo] = [:]
        for video in videos {
            if let season = video.season {
                lastBySeason[season] = video
            }
        }
        guard let maxSeason = lastBySeason.keys.max()
        else { return [:] }
        let status = (detail?.status ?? "").lowercased()
        let ended = status.contains("ended")
            || status.contains("cancel")
            || status.contains("منتهي")
        var result: [String: String] = [:]
        for (season, video) in lastBySeason where season >= 1 {
            result[video.id] = season == maxSeason && ended
                ? store.tr("نهاية المسلسل", "Series finale")
                : store.tr("آخر حلقة بالموسم", "Season finale")
        }
        return result
    }

    private func episodeCard(_ video: MetaVideo,
                             proxy: ScrollViewProxy,
                             finale: String? = nil) -> some View {
        let watched = isEpisodeWatched(video)
        let hideDetails = store.settings.hideSpoilers && !watched
        let progress = episodeProgress(video)
        let isSelected = video.id == activeVideoID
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
                playStream(best.stream, addonName: best.addonName, addonID: best.addonID)
            } else if video.id == activeVideoID,
                      !isLoadingStreams {
                // Same episode, load already finished, nothing
                // auto-qualified: a pending flag here would
                // leak into the NEXT episode's load (no load
                // runs for this press). Land in the source list.
                if !focusStreamList(allowPending: false) {
                    actionNote = store.tr(
                        "ما في رابط يطابق فلاترك الحالية لهذه الحلقة. غيّر الفلاتر في قائمة المصادر أو اختر رابطًا يدويًا.",
                        "No stream matches your current filters for this episode. Change the filters in the source list or pick a stream manually.")
                }
            } else {
                selectEpisode(video)
                // After selectEpisode (it clears stale intents).
                // Same episode but streams still loading: the
                // .task(id:) will not re-run, loadStreams already
                // in flight picks the flag up on completion.
                pendingAutoPlayNext = true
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
                            qualityOverride: detailQuality,
                            maxPixelSize: 960,
                            contentMode: .fit)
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
                    if let finale {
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
                let episodeChanged = video.id != activeVideoID
                selectEpisode(video)
                pendingAutoPlayNext = false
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
                toggleEpisodeWatched(video)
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

    // Formatters are expensive to build; per-card/per-render
    // construction was part of the detail-page lag.
    private static let isoParser = ISO8601DateFormatter()
    private static let isoFractionalParser: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime,
                                   .withFractionalSeconds]
        return formatter
    }()
    private static let dayParser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
    private static let arabicDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ar")
        // Gregorian explicitly: an ar_SA-style locale would
        // otherwise render Hijri dates for episode releases.
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateStyle = .medium
        return formatter
    }()
    private static let englishDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateStyle = .medium
        return formatter
    }()

    private func airDateText(_ released: String) -> String {
        let formatter = store.settings.language == .arabic
            ? Self.arabicDateFormatter
            : Self.englishDateFormatter
        if let date = Self.isoParser.date(from: released)
            ?? Self.isoFractionalParser.date(from: released) {
            return formatter.string(from: date)
        }
        // Date-only: parse and render in UTC so the stated
        // day never shifts with the viewer's time zone.
        guard let date = Self.dayParser.date(
            from: String(released.prefix(10))) else {
            return released
        }
        let utcFormatter = DateFormatter()
        utcFormatter.locale = formatter.locale
        utcFormatter.calendar = Calendar(identifier: .gregorian)
        utcFormatter.dateStyle = .medium
        utcFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        return utcFormatter.string(from: date)
    }

    private func episodeLabel(_ video: MetaVideo) -> String {
        if video.season == 0, let episode = video.episodeNumber {
            return store.tr("حلقة خاصة \(episode)",
                            "Special \(episode)")
        }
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
                .defaultScrollAnchor(.leading)
                .environment(\.layoutDirection,
                             store.settings.language
                                .layoutDirection)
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
        // Filter+sort once per render, not per group.
        let displayed = displayedStreams
        return VStack(alignment: .leading, spacing: 20) {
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
            } else if streamGroups.isEmpty {
                if isLoadingStreams {
                    ProgressView()
                } else {
                    // Distinguish "add-ons timed out" (retry
                    // helps) from "no streams exist".
                    VStack(alignment: .leading, spacing: 18) {
                        Text(streamsFailed
                             ? store.tr(
                                "إضافاتك ما ردّت في الوقت المحدد. تحقق من الاتصال وجرّب مرة ثانية.",
                                "Your add-ons did not answer in time. Check the connection and retry.")
                             : store.tr(
                                "إضافاتك ما رجّعت روابط لهذا العنوان.",
                                "Your add-ons returned no streams for this title."))
                            .font(.system(size: 27))
                            .foregroundColor(
                                store.palette.secondaryText)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                        if !streamDiagnostics.isEmpty {
                            Text(streamDiagnostics)
                                .font(.system(size: 23))
                                .foregroundColor(
                                    store.palette
                                        .secondaryText)
                                .lineLimit(6)
                                .fixedSize(
                                    horizontal: false,
                                    vertical: true)
                        }
                        Button {
                            streamsFailed = false
                            streamsRetryToken += 1
                        } label: {
                            DetailPillLabel(
                                title: store.tr(
                                    "إعادة جلب الروابط",
                                    "Reload Streams"),
                                symbol: "arrow.clockwise",
                                palette: store.palette)
                        }
                        .buttonStyle(SnowyGlassFocusButtonStyle(
                            cornerRadius: 38, scale: 1.04))
                    }
                    .focusSection()
                }
            } else {
                if isLoadingStreams {
                    // Progressive: arrived groups are already
                    // playable below while the rest load.
                    HStack(spacing: 14) {
                        ProgressView()
                        Text(store.tr(
                            "جارٍ جلب روابط إضافية من باقي إضافاتك…",
                            "Still loading streams from your other add-ons…"))
                            .font(.system(size: 25))
                            .foregroundColor(
                                store.palette.secondaryText)
                    }
                }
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
                if displayed.isEmpty {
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
                        let groupStreams = displayed.filter {
                            $0.addonID == group.addon.id
                        }
                        if !groupStreams.isEmpty {
                        // Lazy: hundreds of stream cards in a
                        // plain VStack all laid out up front.
                        LazyVStack(alignment: .leading,
                                   spacing: 18) {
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
                    metaID: subtitleMemoryKey, subtitle: nil)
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
                        metaID: subtitleMemoryKey,
                        subtitle: subtitle)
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
        // Only a file from THIS episode's subtitle list: a
        // remembered URL from another episode must never be
        // handed to the player for this one.
        if let selectedSubtitleURL {
            return subtitles.first { $0.url == selectedSubtitleURL }
        }
        return nil
    }

    /// Subtitle to actually play with (item 38): the chosen file,
    /// else a file in the language remembered for this show,
    /// else nil = player's preferred-language automatic pick.
    /// ar/ara/arabic and en/eng/english are the same choice;
    /// a raw hasPrefix missed ara<->ar and matched unrelated
    /// codes sharing a prefix.
    static func subtitleLanguageMatches(_ lang: String,
                                        _ wanted: String) -> Bool {
        func canonical(_ value: String) -> String {
            let base = value.lowercased()
                .split(whereSeparator: { $0 == "-" || $0 == "_" })
                .first.map(String.init) ?? value.lowercased()
            switch base {
            case "ar", "ara", "arabic", "العربية", "عربي":
                return "ar"
            case "en", "eng", "english":
                return "en"
            default:
                return base
            }
        }
        return canonical(lang) == canonical(wanted)
    }

    private var effectiveSubtitle: AddonSubtitle? {
        if let chosenSubtitle { return chosenSubtitle }
        if let language = store.serverMemory(metaID: preview.id)?
            .subtitleLanguage, !language.isEmpty {
            return subtitles.first {
                Self.subtitleLanguageMatches($0.lang, language)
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
        cachedMySettings
    }

    private func computeMySettingsStream() -> RankedStream? {
        // Candidates must pass the Settings auto filters and be
        // auto-playable; the chips below narrow them further.
        let candidates = rankedStreams.filter { ranked in
            StreamRanker.isAutoCandidate(
                stream: ranked.stream, settings: store.settings)
                && StreamRanker.passesAutoFilters(
                    info: ranked.info, settings: store.settings)
                && passesChipFilters(ranked)
        }
        // Server memory wins inside the matching set (same rule
        // as bestStream), else the highest-ranked match.
        if let best = bestStream,
           candidates.contains(where: { $0.id == best.id }) {
            return best
        }
        return candidates.enumerated().max {
            ($0.element.score, -$0.offset)
                < ($1.element.score, -$1.offset)
        }?.element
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
        if remuxOnlyFilter {
            parts.append(store.tr("ريمكس فقط", "Remux only"))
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
                           addonName: matched.addonName, addonID: matched.addonID)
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
            ForEach(Array(badges.prefix(5).enumerated()),
                    id: \.offset) { _, badge in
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
                    setSortOrder(.smart)
                }
                filterChip(store.tr("الجودة", "Quality"),
                           selected: sortOrder == .quality) {
                    setSortOrder(.quality)
                }
                filterChip(store.tr("الحجم", "Size"),
                           selected: sortOrder == .size) {
                    setSortOrder(.size)
                }
                filterChip(store.tr("حسب الإضافة", "By Add-on"),
                           selected: sortOrder == .addonOrder) {
                    setSortOrder(.addonOrder)
                }
            }
            filterRow(title: store.tr("فلتر الجودة",
                                      "Quality Filter")) {
                filterChip(store.tr("الكل", "All"),
                           selected: qualityFilter == nil) {
                    qualityFilter = nil; saveGlobalFilters()
                }
                filterChip("4K", selected: qualityFilter == 4) {
                    qualityFilter = 4; saveGlobalFilters()
                }
                filterChip("1080p", selected: qualityFilter == 3) {
                    qualityFilter = 3; saveGlobalFilters()
                }
                filterChip("720p", selected: qualityFilter == 2) {
                    qualityFilter = 2; saveGlobalFilters()
                }
                filterChip("SD", selected: qualityFilter == 1) {
                    qualityFilter = 1; saveGlobalFilters()
                }
            }
            filterRow(title: "HDR") {
                filterChip(store.tr("الكل", "All"),
                           selected: hdrFilter == nil) {
                    hdrFilter = nil; saveGlobalFilters()
                }
                filterChip("Dolby Vision",
                           selected: hdrFilter == .dolbyVision) {
                    hdrFilter = .dolbyVision; saveGlobalFilters()
                }
                filterChip("HDR10+",
                           selected: hdrFilter == .hdr10Plus) {
                    hdrFilter = .hdr10Plus; saveGlobalFilters()
                }
                filterChip("HDR10",
                           selected: hdrFilter == .hdr10) {
                    hdrFilter = .hdr10; saveGlobalFilters()
                }
                filterChip("HLG", selected: hdrFilter == .hlg) {
                    hdrFilter = .hlg; saveGlobalFilters()
                }
            }
            filterRow(title: store.tr("المصدر", "Source")) {
                filterChip(store.tr("الكل", "All"),
                           selected: !remuxOnlyFilter) {
                    remuxOnlyFilter = false
                    saveGlobalFilters()
                }
                filterChip("REMUX", selected: remuxOnlyFilter) {
                    remuxOnlyFilter = true
                    saveGlobalFilters()
                }
            }
        }
        .padding(24)
        .frostedGlass(cornerRadius: 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func setSortOrder(_ order: StreamSortOrder) {
        sortOrder = order
        // Global: the choice survives leaving the title.
        store.settings.streamSortOrder = order
        refreshDisplayedCache()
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
    private func debridResolved(_ stream: AddonStream,
                                contextID: String? = nil) async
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
        // Confirmation identity: provider + hash + file +
        // episode/profile context. Confirming one file can
        // never authorise adding a different one.
        let confirmKey = [
            "\(provider)", infoHash.lowercased(),
            stream.fileIdx.map(String.init) ?? "-",
            contextID ?? activeVideoID,
            store.activeProfileID,
        ].joined(separator: "|")
        debridResolving = true
        debridStatus = store.tr(
            "جارٍ تحويل رابط التورنت عبر \(provider.label)… ممكن ياخذ ثواني إذا كان مخزّنًا عندهم.",
            "Converting the torrent stream via \(provider.label)… a few seconds if it is cached with them.")
        defer { debridResolving = false }
        do {
            let url = try await DebridService.resolve(
                settings: store.settings, infoHash: infoHash,
                fileIdx: stream.fileIdx,
                allowUncachedAdd: pendingUncachedKey == confirmKey)
            pendingUncachedKey = nil
            debridStatus = nil
            var resolved = stream
            resolved.url = url.absoluteString
            resolved.infoHash = nil
            return resolved
        } catch {
            if DebridService.isUncachedConfirmation(error) {
                pendingUncachedKey = confirmKey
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
                            addonName: String? = nil,
                            addonID: String? = nil) {
        // One attempt at a time: double presses used to spawn
        // two resolves/presentations and double-write memory.
        // The guard releases on failure (so the uncached-
        // debrid confirm press still works) and on player
        // dismissal; it is NOT a disabled button, so focus
        // is never lost.
        // Kids profile switched in under an open adult title:
        // known over-limit certification never plays.
        guard store.kidsAllows(meta) else {
            actionNote = store.tr(
                "هذا العنوان غير متاح في ملف الأطفال.",
                "This title is not available in the kids profile.")
            return
        }
        guard !playInFlight, playback == nil,
              stream.isPlayable || stream.isDebridResolvable
        else { return }
        playInFlight = true
        playGeneration += 1
        let generation = playGeneration
        let profileID = store.activeProfileID
        let info = StreamParser.parse(stream)
        // Snapshot everything episode-specific NOW. The async
        // path below (Debrid resolve, Trakt pull) used to read
        // activeVideoID/subtitles/effectiveSubtitle AFTER the
        // awaits, so switching episode mid-resolve played the
        // stream as the wrong episode with the wrong subtitle
        // file and resume position.
        let videoID = activeVideoID
        let episode = activeVideo
        let subtitleList = subtitles
        let preferredSubtitle = effectiveSubtitle
        // Only an actually-chosen/remembered language is
        // written back; folding in the Settings default here
        // froze it into server memory, so later Settings
        // changes were ignored for this title forever.
        let subtitleLanguage = chosenSubtitle?.lang
            ?? store.serverMemory(metaID: preview.id)?
                .subtitleLanguage
        let title = meta.name
        let subtitleLine: String = {
            var parts: [String] = []
            if let episode, let season = episode.season,
               let number = episode.episodeNumber {
                parts.append("S\(season)E\(number)")
            }
            if let year = meta.displayYear, !year.isEmpty {
                parts.append(year)
            }
            if let runtimeMinutes = parsedRuntimeMinutes {
                parts.append("\(runtimeMinutes) min")
            }
            return parts.joined(separator: " • ")
        }()
        let poster = meta.poster
        let genres = meta.genres ?? []
        let hasNext = nextVideo != nil
        let hasPrevious = previousVideo != nil
        let runtimeMinutes = parsedRuntimeMinutes
        // Server memory is written only AFTER the stream
        // actually starts (below): remembering before Debrid
        // resolution / Infuse handoff poisoned the memory with
        // servers that never played.
        @MainActor func rememberAfterSuccess() {
            // Key memory by add-on IDENTITY (manifest URL),
            // not display name: two same-named add-on configs
            // shared one memory and restored each other's
            // server. Legacy name-keyed memories still match
            // in computeBestStream.
            guard let identity = addonID ?? addonName
            else { return }
            store.rememberServer(
                metaID: preview.id, addonName: identity,
                info: info, subtitleLanguage: subtitleLanguage)
        }
        playTask?.cancel()
        playTask = Task { @MainActor in
            @MainActor func stillCurrent() -> Bool {
                // Hoisted out of the && autoclosure, which is
                // nonisolated and cannot touch the @MainActor
                // store (compile error in Swift 6 mode).
                let generationCurrent =
                    generation == playGeneration
                let profileCurrent =
                    profileID == store.activeProfileID
                return generationCurrent && profileCurrent
                    && !Task.isCancelled
            }
            guard let ready = await debridResolved(
                stream, contextID: videoID) else {
                if stillCurrent() { playInFlight = false }
                return
            }
            // Episode/profile changed mid-resolve: do not
            // present the old episode under the new selection.
            guard stillCurrent(), videoID == activeVideoID
            else {
                if generation == playGeneration {
                    playInFlight = false
                }
                return
            }
            // Every play path funnels through here (Play,
            // «إعداداتي», episode press, stream row,
            // comparison), so this is the one routing decision:
            // the external-Infuse preference, plus — only when
            // the user turned it on — Dolby Vision Profile
            // 7/FEL streams, which Infuse presents natively.
            let routeToInfuse =
                store.settings.playerPreference == .externalInfuse
                || (store.settings.routeProfile7ToInfuse
                    && info.dvProfileLabel == "Profile 7 FEL")
            if routeToInfuse {
                let opened = await playInInfuse(
                    ready, videoID: videoID, episode: episode,
                    subtitleList: subtitleList,
                    preferredSubtitle: preferredSubtitle)
                if opened, stillCurrent() {
                    rememberAfterSuccess()
                }
                // Infuse is external: release the guard either
                // way so returning to Wamda can play again.
                if generation == playGeneration {
                    playInFlight = false
                }
            } else {
                await store.trakt.pullSync(force: true)
                guard stillCurrent(),
                      videoID == activeVideoID else {
                    if generation == playGeneration {
                        playInFlight = false
                    }
                    return
                }
                let fraction: Double? = episode.map {
                    episodeProgress($0)
                } ?? movieProgress()
                let resume = (fraction ?? 0) > 0
                    && (fraction ?? 0) < 0.95
                    ? (fraction ?? 0)
                        * Double(runtimeMinutes ?? 0) * 60
                    : 0
                playback = PlaybackRequest(
                    stream: ready,
                    title: title,
                    subtitleLine: subtitleLine,
                    type: preview.type,
                    videoID: videoID,
                    metaID: preview.id,
                    poster: poster,
                    resumeSeconds: resume,
                    subtitles: subtitleList,
                    genres: genres,
                    hasNextEpisode: hasNext,
                    hasPreviousEpisode: hasPrevious,
                    // Never a remembered URL from another
                    // episode: only this episode's chosen file.
                    preferredSubtitleURL: preferredSubtitle?.url,
                    preferredSubtitleTrackName:
                        preferredSubtitle?.trackName)
                rememberAfterSuccess()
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
        let lines = streamDetailLines(info)
        return Button {
            playStream(stream, addonName: ranked.addonName, addonID: ranked.addonID)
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
                        ForEach(Array(lines.enumerated()),
                                id: \.offset) { _, line in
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
            // Bright only under REAL focus: keying this off
            // the FocusState value left a stale bright card
            // beside the actually-focused element (dual
            // cursor) when focus moved to a non-stream row.
            .modifier(StreamCardBackground())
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
                guard !playInFlight, playback == nil else {
                    return
                }
                playInFlight = true
                playGeneration += 1
                let generation = playGeneration
                let profileID = store.activeProfileID
                let episodeID = activeVideoID
                let addonID = ranked.addonID
                let info = ranked.info
                let subtitleLanguage = chosenSubtitle?.lang
                    ?? store.serverMemory(metaID: preview.id)?
                        .subtitleLanguage
                playTask?.cancel()
                playTask = Task { @MainActor in
                    defer {
                        if generation == playGeneration {
                            playInFlight = false
                        }
                    }
                    guard let ready = await debridResolved(
                        stream, contextID: episodeID),
                          generation == playGeneration,
                          profileID == store.activeProfileID,
                          episodeID == activeVideoID
                    else { return }
                    if await playInInfuse(ready),
                       generation == playGeneration,
                       profileID == store.activeProfileID {
                        store.rememberServer(
                            metaID: preview.id,
                            addonName: addonID, info: info,
                            subtitleLanguage: subtitleLanguage)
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
    /// Returns true only when Infuse actually opened, so
    /// callers can defer server memory until success.
    @MainActor
    @discardableResult
    private func playInInfuse(
        _ stream: AddonStream,
        videoID: String? = nil,
        episode: MetaVideo? = nil,
        subtitleList: [AddonSubtitle]? = nil,
        preferredSubtitle: AddonSubtitle? = nil
    ) async -> Bool {
        // Snapshot before any await (see playStream).
        let videoID = videoID ?? activeVideoID
        let episode = episode ?? activeVideo
        let subtitleList = subtitleList ?? subtitles
        let preferredSubtitle = preferredSubtitle
            ?? effectiveSubtitle
        guard stream.isPlayable, let streamURL = stream.url
        else { return false }
        guard ExternalPlayerService.isInfuseAvailable else {
            externalPlayerMessage = store.tr(
                "Infuse غير مثبّت على هذا الجهاز. ثبّته من App Store (إصدار 8.4.7 أو أحدث) أو شغّل الرابط بمشغّل Wamda الداخلي.",
                "Infuse is not installed on this device. Install it from the App Store (8.4.7 or later), or play this stream with Wamda's built-in player.")
            return false
        }

        await store.trakt.pullSync(force: true)

        // Furthest progress under any identity alias; a
        // finished title (>=95%) restarts instead of resuming
        // at the credits in Infuse.
        let fraction = episode.map { episodeProgress($0) }
            ?? movieProgress()
        var positionSeconds: Int?
        if fraction > 0, fraction < 0.95,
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
        let subtitle = preferredSubtitle ?? subtitleList.first {
            Self.subtitleLanguageMatches($0.lang, preferred)
        } ?? subtitleList.first

        let opened = await ExternalPlayerService.openInInfuse(
            streamURL: streamURL,
            positionSeconds: positionSeconds,
            filename: filename,
            subtitleURL: subtitle?.url)

        if !opened {
            externalPlayerMessage = store.tr(
                "ما قدرنا نفتح Infuse. تأكد إنه مثبّت ومحدّث، أو جرّب مشغّل Wamda الداخلي.",
                "Could not open Infuse. Make sure it is installed and up to date, or try Wamda's built-in player.")
            return false
        } else if !stream.requestHeaders.isEmpty {
            externalPlayerMessage = store.tr(
                "تنبيه: هذا الرابط يحتاج هيدرز خاصة ما تنتقل لـ Infuse، فممكن يفشل هناك. مشغّل Wamda الداخلي يدعمها.",
                "Note: this stream needs custom headers that cannot be passed to Infuse, so it may fail there. Wamda's built-in player supports them.")
        } else {
            externalPlayerMessage = nil
        }
        return true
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

    /// First occurrence wins; duplicate ids from add-ons
    /// (videos/cast/similar/subtitles) broke ForEach identity
    /// and focus.
    private static func deduped<T, K: Hashable>(
        _ items: [T], by key: (T) -> K) -> [T] {
        var seen = Set<K>()
        return items.filter { seen.insert(key($0)).inserted }
    }

    @MainActor
    private func loadDetail() async {
        detailGeneration += 1
        let generation = detailGeneration
        let profileID = store.activeProfileID
        @MainActor func stillCurrent() -> Bool {
            generation == detailGeneration
                && profileID == store.activeProfileID
                && !Task.isCancelled
        }
        let client = store.addonClient
        // Arabic-preferring merged meta from ALL metadata
        // add-ons, delivered progressively: the page renders
        // the first good answer while slower add-ons merge in,
        // instead of blocking on the slowest one.
        let loaded = await client.bestMeta(
            addons: store.enabledAddons, type: preview.type,
            id: preview.id, preview: preview,
            onPartial: { partial in
                guard stillCurrent() else { return }
                var partial = partial
                partial.videos = Self.deduped(
                    AddonClient.sortedVideos(partial.videos)
                        ?? [], by: \.id)
                detail = partial
                if defaultVideoID == nil {
                    refreshDefaultEpisode()
                }
            })
        guard stillCurrent() else { return }
        guard var loaded else {
            // Failure is visible and retryable, not a silent
            // preview-only page.
            detailFailed = detail == nil
            castLoaded = true
            similarLoaded = true
            return
        }
        detailFailed = false
        loaded.videos = Self.deduped(
            AddonClient.sortedVideos(loaded.videos) ?? [],
            by: \.id)
        detail = loaded
        // Episode identity is known now: restore that
        // episode's subtitle-file choice (onAppear ran before
        // the episode list existed).
        refreshDefaultEpisode()
        if subtitleChoiceLoaded { restoreSubtitleChoice() }
        // Ratings, cast and similar in parallel — ratings used
        // to be awaited before cast/similar even started.
        extrasTasks.forEach { $0.cancel() }
        extrasTasks = [
            Task { @MainActor in
                let fetched = await RatingsService.ratings(
                    for: loaded, store: store)
                guard stillCurrent() else { return }
                ratings = fetched
            },
            Task { @MainActor in
                let fetched = await DiscoveryService.cast(
                    for: loaded)
                guard stillCurrent() else { return }
                castMembers = Self.deduped(fetched, by: \.id)
                castLoaded = true
            },
            Task { @MainActor in
                let fetched = await DiscoveryService.similar(
                    for: loaded, store: store)
                guard stillCurrent() else { return }
                // Never recommend the title itself.
                similarTitles = Self.deduped(
                    fetched.filter { $0.id != preview.id },
                    by: \.id)
                similarLoaded = true
            },
        ]
    }

    @MainActor
    private func loadStreams() async {
        // Capture the requested ID up front. Every result is
        // discarded if the selection has moved on since —
        // `.task(id:)` cancellation alone is not enough because
        // the client's per-add-on error handling can still
        // return (partial/stale) groups, which used to
        // overwrite the new episode's streams.
        streamsGeneration += 1
        let generation = streamsGeneration
        let profileID = store.activeProfileID
        @MainActor func stillCurrent(_ requestedID: String) -> Bool {
            generation == streamsGeneration
                && profileID == store.activeProfileID
                && streamRequestID == requestedID
                && !Task.isCancelled
        }
        guard let requestedID = streamRequestID else {
            streamDiagnostics =
                "no-episode-id type=\(canonicalStreamType) candidates=[\(candidateStreamIDs.joined(separator: ","))]"
            // Series with no episode selected/known yet: issue
            // no series-level request (see streamRequestID).
            streamGroups = []
            cachedRanked = []
            cachedDisplayed = []
            cachedBest = nil
            cachedMySettings = nil
            subtitles = []
            isLoadingStreams = false
            return
        }
        guard !store.enabledAddons.isEmpty else {
            streamDiagnostics =
                "no-enabled-addons type=\(canonicalStreamType) id=\(requestedID) candidates=[\(candidateStreamIDs.joined(separator: ","))]"
            pendingAutoPlayNext = false
            pendingStreamFocus = false
            streamGroups = []
            cachedRanked = []
            cachedDisplayed = []
            cachedBest = nil
            cachedMySettings = nil
            subtitles = []
            isLoadingStreams = false
            return
        }
        isLoadingStreams = true
        streamsFailed = false
        streamDiagnostics = ""
        CrashBreadcrumb.mark(
            "streams:start id=\(requestedID) type=\(canonicalStreamType) candidates=[\(candidateStreamIDs.joined(separator: ","))] addons=\(store.enabledAddons.count)")
        // Previous episode's streams/subtitles must not stay
        // playable while this episode loads.
        streamGroups = []
        cachedRanked = []
        cachedDisplayed = []
        cachedBest = nil
        cachedMySettings = nil
        rankedSignature = ""
        subtitles = []
        arabicSubtitles = nil
        let client = store.addonClient
        // Subtitles load in the background: they used to be
        // awaited after streams (plus an Arabic-availability
        // re-query of every subtitle add-on), keeping
        // isLoadingStreams true and Play blocked long after
        // the streams themselves had arrived.
        subtitleTask?.cancel()
        subtitleTask = Task { @MainActor in
            let fetched = await client.allSubtitles(
                addons: store.enabledAddons,
                type: canonicalStreamType,
                videoID: requestedID)
            guard stillCurrent(requestedID) else { return }
            // Picker identity is the URL: duplicates collided.
            subtitles = Self.deduped(fetched, by: \.url)
            if fetched.contains(where: {
                DiscoveryService.isArabicLanguage($0.lang)
            }) {
                arabicSubtitles = true
            } else {
                // Title-level check (cached) as a background
                // extra; never blocks streams/Play.
                var ids = [preview.id]
                if requestedID != preview.id {
                    ids.append(requestedID)
                }
                let available = await DiscoveryService
                    .arabicSubtitlesAvailable(
                        store: store, type: canonicalStreamType,
                        videoIDs: ids)
                guard stillCurrent(requestedID) else {
                    return
                }
                arabicSubtitles = available ? true : nil
            }
        }
        // Streams arrive progressively per add-on; the list and
        // Play work on the first answers.
        let result = await client.allStreamsResult(
            addons: store.enabledAddons,
            type: canonicalStreamType,
            videoID: requestedID,
            alternateVideoID: alternateStreamRequestID,
            candidateVideoIDs: candidateStreamIDs,
            onPartial: { groups in
                guard stillCurrent(requestedID) else { return }
                streamGroups = groups
                refreshRankedCache(force: true)
            })
        guard stillCurrent(requestedID) else { return }
        streamGroups = result.groups
        refreshRankedCache(force: true)
        streamsFailed = result.groups.isEmpty
            && result.candidates > 0
            && result.failures >= result.candidates
        streamDiagnostics =
            "type=\(canonicalStreamType) id=\(requestedID) candidates=[\(candidateStreamIDs.joined(separator: ","))] addons=\(result.candidates) failures=\(result.failures) — "
            + result.diagnostics
        CrashBreadcrumb.mark(
            "streams:done id=\(requestedID) groups=\(result.groups.count) total=\(result.groups.reduce(0) { $0 + $1.streams.count }) failures=\(result.failures)/\(result.candidates)")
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
                playStream(best.stream, addonName: best.addonName, addonID: best.addonID)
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


/// Stream-card fill: brighter blue-grey only while the card
/// genuinely holds focus (environment), never from a stale
/// FocusState value.
private struct StreamCardBackground: ViewModifier {
    @Environment(\.isFocused) private var isFocused
    func body(content: Content) -> some View {
        content.background(
            RoundedRectangle(cornerRadius: 28,
                             style: .continuous)
                .fill(LinearGradient(
                    colors: isFocused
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

    func updateUIView(_ view: TrailerPreviewUIView,
                      context: Context) {
        // URL/headers changed under a live preview (new
        // trailer answer): restart instead of playing stale.
        view.start(url: url, headers: headers)
    }

    static func dismantleUIView(_ view: TrailerPreviewUIView,
                                coordinator: ()) {
        view.stop()
    }
}

final class TrailerPreviewUIView: UIView {
    private var player: AVPlayer?
    private var looper: AVPlayerLooper?
    private var currentURL: URL?
    private var currentHeaders: [String: String] = [:]

    override class var layerClass: AnyClass { AVPlayerLayer.self }

    func start(url: URL, headers: [String: String]) {
        guard currentURL != url
                || currentHeaders != headers else { return }
        stop()
        currentURL = url
        currentHeaders = headers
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
        player?.replaceCurrentItem(with: nil)
        (layer as? AVPlayerLayer)?.player = nil
        player = nil
        looper = nil
        currentURL = nil
        currentHeaders = [:]
    }
}
