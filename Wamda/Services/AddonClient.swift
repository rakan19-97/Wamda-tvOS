import Foundation

/// Generic client for the Stremio add-on protocol (HTTP transport).
/// Spec: https://stremio.github.io/stremio-addon-sdk/protocol.html
///
/// Wamda ships with no add-ons. Every request here goes to a base URL the
/// user imported themselves.
struct AddonClient {
    var session: URLSession = .shared
    /// Preferred metadata language (item 21). Propagation, in
    /// order of safety:
    /// 1. `Accept-Language` header on EVERY request — the route
    ///    Stremio itself relies on for add-ons that localize by
    ///    header, and harmless to add-ons that ignore it. This
    ///    was missing entirely, so header-localizing add-ons
    ///    answered in their English default while the same
    ///    add-on in Stremio answered Arabic.
    /// 2. The protocol `language` extra arg, with the add-on's
    ///    own declared option spelling, ONLY where the manifest
    ///    declares a language surface (catalog extra / config).
    ///    Unknown extras are never sent blindly up front — some
    ///    add-ons 404 on them, which would blank catalogs.
    /// 3. For meta only: when the plain answer is not in the
    ///    preferred language, retry with the extra arg and then
    ///    a `?language=` query, keeping whichever answer is
    ///    actually more Arabic. A failed retry changes nothing.
    /// Add-ons that bake language into their manifest URL config
    /// (AIOMetadata etc.) keep working through all of this: the
    /// config path segment is never touched.
    var preferredLanguage: String? = "ar"

    /// Accept-Language value for the preferred language.
    private var acceptLanguage: String? {
        guard let preferredLanguage, !preferredLanguage.isEmpty
        else { return nil }
        if preferredLanguage.lowercased().hasPrefix("ar") {
            return "ar-SA,ar;q=0.9,en;q=0.5"
        }
        return "\(preferredLanguage),en;q=0.5"
    }

    enum ClientError: LocalizedError {
        case badURL(String)
        case httpStatus(Int, String)
        case emptyResponse
        case invalidManifest(String)
        case badResponse(String)

        var errorDescription: String? {
            switch self {
            case .badURL(let url): return "رابط غير صالح: \(url)"
            case .httpStatus(let code, let url): return "HTTP \(code) — \(url)"
            case .emptyResponse: return "استجابة فارغة من الإضافة"
            case .invalidManifest(let url):
                return "الرابط ما رجّع manifest إضافة صالح (تأكد أنه رابط manifest.json من صفحة إعداد الإضافة): \(url)"
            case .badResponse(let url):
                return "الإضافة رجّعت ردًا غير مفهوم: \(url)"
            }
        }
    }

    // MARK: Manifest

    func fetchManifest(manifestURL: String) async throws -> AddonManifest {
        let manifest: AddonManifest = try await get(manifestURL)
        // Tolerant decoding accepts ANY JSON object (an error
        // page, a configure-page API…), which used to import a
        // nameless empty add-on that never produced anything.
        // A real manifest always carries an id and at least
        // catalogs or resources.
        guard !manifest.id.isEmpty,
              (manifest.catalogs?.isEmpty == false)
                || (manifest.resources?.isEmpty == false)
        else {
            throw ClientError.invalidManifest(manifestURL)
        }
        return manifest
    }

    // MARK: Resources

    func catalog(
        addon: InstalledAddon,
        type: String,
        catalogID: String,
        extra: [String: String] = [:]
    ) async throws -> [MetaPreview] {
        var extra = extra
        if extra["language"] == nil, let preferredLanguage,
           let declared = addon.manifest.declaredLanguageValue(
               preferred: preferredLanguage,
               catalogType: type, catalogID: catalogID) {
            extra["language"] = declared
        }
        // Required extras beyond search/language (genre, year…)
        // must be present or the add-on 404s the whole catalog
        // — search into such a catalog silently returned
        // nothing. Fill each from its declared options,
        // preferring an "all/none" choice.
        if let catalog = addon.manifest.catalogs?.first(where: {
            $0.type == type && $0.id == catalogID
        }) {
            for declared in catalog.extra ?? []
            where declared.isRequired == true
                && extra[declared.name] == nil
                && declared.name != "search"
                && declared.name != "language"
                && declared.name != "skip" {
                let options = declared.options ?? []
                if let all = options.first(where: {
                    let value = $0.lowercased()
                    return value.contains("all")
                        || value.contains("none")
                        || $0.contains("الكل")
                }) {
                    extra[declared.name] = all
                } else if let first = options.first {
                    extra[declared.name] = first
                }
            }
        }
        let url = resourceURL(
            addon: addon, resource: "catalog",
            type: type, id: catalogID, extra: extra)
        let response: CatalogResponse = try await get(url)
        // Drop id-less/name-less rows: duplicate empty IDs
        // collide in SwiftUI lists and posters vanish.
        return response.metas.compactMap { meta in
            guard !meta.id.isEmpty, !meta.name.isEmpty
            else { return nil }
            var copy = meta
            copy.sourceManifestURL = addon.manifestURL
            return copy
        }
    }

    func meta(addon: InstalledAddon, type: String, id: String) async throws -> MetaDetail {
        // Collect every answer this add-on gives (declared-
        // language, plain, extra-arg retry, query retry) and
        // MERGE them field-by-field preferring Arabic. The old
        // flow returned the first declared-language answer even
        // when it was English, and only retried when BOTH name
        // and description lacked Arabic — the common case
        // (Arabic title, English synopsis, or vice versa) never
        // retried, which is exactly "some titles missing Arabic".
        var answers: [MetaDetail] = []
        var lastError: Error?
        func fetch(_ url: String) async {
            do {
                let response: MetaResponse = try await get(url)
                if !response.meta.id.isEmpty
                    || !response.meta.name.isEmpty {
                    answers.append(response.meta)
                }
            } catch {
                lastError = error
            }
        }
        let plainURL = resourceURL(
            addon: addon, resource: "meta", type: type, id: id)
        if let preferredLanguage,
           let declared = addon.manifest.declaredLanguageValue(
               preferred: preferredLanguage) {
            await fetch(resourceURL(
                addon: addon, resource: "meta",
                type: type, id: id,
                extra: ["language": declared]))
        }
        if answers.isEmpty || needsArabicRetry(answers) {
            await fetch(plainURL)
        }
        if needsArabicRetry(answers), let preferredLanguage,
           preferredLanguage.lowercased().hasPrefix("ar") {
            // Undeclared surface but a non-Arabic field remains:
            // the add-on may still honour the extra arg or a
            // language query (both are how Stremio-ecosystem
            // add-ons localize when they don't declare it).
            await fetch(resourceURL(
                addon: addon, resource: "meta",
                type: type, id: id,
                extra: ["language": preferredLanguage]))
            if needsArabicRetry(answers) {
                let separator = plainURL.contains("?") ? "&" : "?"
                await fetch(plainURL
                    + separator + "language=\(preferredLanguage)")
            }
        }
        guard let merged = Self.mergedMeta(answers) else {
            throw lastError ?? ClientError.emptyResponse
        }
        return merged
    }

    /// True while any headline field still lacks Arabic (name
    /// OR description) — either one missing is worth a retry.
    private func needsArabicRetry(_ answers: [MetaDetail]) -> Bool {
        guard let preferredLanguage,
              preferredLanguage.lowercased().hasPrefix("ar"),
              let best = Self.mergedMeta(answers)
        else { return false }
        return Self.arabicScore(best.name) == 0
            || Self.arabicScore(best.description ?? "") == 0
    }

    /// Field-by-field merge of meta answers, Arabic preferred,
    /// empty treated as missing (an empty-string description
    /// used to block the Arabic one from another answer).
    static func mergedMeta(_ answers: [MetaDetail]) -> MetaDetail? {
        guard var merged = answers.max(by: {
            metaArabicScore($0) < metaArabicScore($1)
        }) else { return nil }
        for other in answers {
            mergeFields(from: other, into: &merged)
        }
        return merged
    }

    static func mergeFields(from other: MetaDetail,
                            into merged: inout MetaDetail) {
        func missing(_ value: String?) -> Bool {
            value?.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty ?? true
        }
        if arabicScore(other.name) > arabicScore(merged.name)
            || (missing(merged.name) && !missing(other.name)) {
            merged.name = other.name
            // Poster/logo usually carry the localized title
            // art with the Arabic name; take them together.
            if let poster = other.poster { merged.poster = poster }
            if let logo = other.logo { merged.logo = logo }
            if let background = other.background {
                merged.background = background
            }
        }
        if arabicScore(other.description ?? "")
            > arabicScore(merged.description ?? "")
            || (missing(merged.description)
                && !missing(other.description)) {
            merged.description = other.description
        }
        if arabicScore((other.genres ?? []).joined())
            > arabicScore((merged.genres ?? []).joined())
            || (merged.genres?.isEmpty ?? true)
                && !(other.genres?.isEmpty ?? true) {
            merged.genres = other.genres
        }
        merged.videos = mergedVideos(
            merged.videos, other.videos)
        if castScore(other.castCredits)
            > castScore(merged.castCredits) {
            merged.castCredits = other.castCredits
            merged.cast = other.cast
            merged.director = other.director
        }
        // Fill gaps from any answer, Arabic or not.
        if missing(merged.poster) { merged.poster = other.poster }
        if missing(merged.background) {
            merged.background = other.background
        }
        if missing(merged.logo) { merged.logo = other.logo }
        if merged.recommendations?.isEmpty ?? true {
            merged.recommendations = other.recommendations
        }
        if merged.trailerStreams?.isEmpty ?? true {
            merged.trailerStreams = other.trailerStreams
        }
        if merged.imdbRating == nil {
            merged.imdbRating = other.imdbRating
        }
        if missing(merged.imdbID) { merged.imdbID = other.imdbID }
        if missing(merged.runtime) { merged.runtime = other.runtime }
        if missing(merged.releaseInfo) {
            merged.releaseInfo = other.releaseInfo
        }
        if merged.year == nil { merged.year = other.year }
        if missing(merged.certification) {
            merged.certification = other.certification
        }
        if missing(merged.status) { merged.status = other.status }
    }

    /// Per-episode merge: the Arabic answer's titles/synopses
    /// over the richer answer's stills/dates, matched by
    /// season+episode (then id). Wholesale replacement used
    /// to drop thumbnails or whole seasons.
    static func mergedVideos(_ base: [MetaVideo]?,
                             _ other: [MetaVideo]?)
        -> [MetaVideo]? {
        guard let other, !other.isEmpty else { return base }
        guard var result = base, !result.isEmpty else {
            return other
        }
        func key(_ video: MetaVideo) -> String {
            if let season = video.season,
               let episode = video.episodeNumber {
                return "s\(season)e\(episode)"
            }
            return video.id
        }
        var indexByKey: [String: Int] = [:]
        for (index, video) in result.enumerated() {
            indexByKey[key(video)] = index
        }
        for video in other {
            guard let index = indexByKey[key(video)] else {
                indexByKey[key(video)] = result.count
                result.append(video)
                continue
            }
            var current = result[index]
            if arabicScore(video.displayTitle)
                > arabicScore(current.displayTitle) {
                current.title = video.title ?? video.name
                current.name = video.name
            }
            let otherOverview = video.overview ?? video.description
            let currentOverview = current.overview
                ?? current.description
            if arabicScore(otherOverview ?? "")
                > arabicScore(currentOverview ?? "")
                || (currentOverview?.isEmpty ?? true)
                    && !(otherOverview?.isEmpty ?? true) {
                current.overview = otherOverview
            }
            if current.thumbnail == nil {
                current.thumbnail = video.thumbnail
            }
            if current.released == nil {
                current.released = video.released
            }
            if current.season == nil { current.season = video.season }
            if current.episode == nil {
                current.episode = video.episode
            }
            result[index] = current
        }
        return result
    }

    /// Best meta across EVERY enabled meta add-on, merged
    /// field-by-field preferring Arabic (item 21). The old
    /// detail flow took the first answering add-on — usually
    /// the catalog/stream add-on that produced the poster,
    /// in English — and never asked the metadata add-on
    /// (AIOMetadata/Cinemeta/TMDB) that Stremio shows Arabic
    /// from. DetailView should call this instead of its
    /// first-answer loop.
    func bestMeta(addons: [InstalledAddon], type: String,
                  id: String,
                  preview: MetaPreview? = nil) async -> MetaDetail? {
        // Candidate IDs: the catalog id, plus the IMDb id when
        // the preview carries one separately. A tmdb:-keyed
        // catalog item never matched a meta add-on declaring
        // idPrefixes ["tt"] (and vice versa), so the Arabic
        // metadata add-on was never even asked.
        var candidateIDs = [id]
        if let imdbID = preview?.resolvedIMDbID,
           !candidateIDs.contains(imdbID) {
            candidateIDs.append(imdbID)
        }
        // (addon, idToQuery): first candidate ID the add-on's
        // meta resource claims.
        var jobs: [(InstalledAddon, String)] = []
        for addon in addons where addon.isEnabled {
            guard let resource = addon.manifest
                .resource(named: "meta"),
                  let queryID = candidateIDs.first(where: {
                      resource.matches(type: type, id: $0)
                  }) else { continue }
            jobs.append((addon, queryID))
        }
        guard !jobs.isEmpty else { return nil }
        let fetched = await withTaskGroup(
            of: (Int, MetaDetail?).self
        ) { group in
            for (index, job) in jobs.enumerated() {
                group.addTask {
                    (index, try? await self.meta(
                        addon: job.0, type: type, id: job.1))
                }
            }
            var collected: [(Int, MetaDetail?)] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.0 < $1.0 }
                .compactMap { $0.1 }
        }
        guard var merged = Self.mergedMeta(fetched)
        else { return nil }
        // The catalog preview itself may be the Arabic source
        // (Arabic catalog, English meta add-on).
        if let preview {
            if Self.arabicScore(preview.name)
                > Self.arabicScore(merged.name) {
                merged.name = preview.name
                if let poster = preview.poster {
                    merged.poster = poster
                }
            }
            if Self.arabicScore(preview.description ?? "")
                > Self.arabicScore(merged.description ?? "")
                || (merged.description?.isEmpty ?? true)
                    && !(preview.description?.isEmpty ?? true) {
                merged.description = preview.description
            }
            if Self.arabicScore((preview.genres ?? []).joined())
                > Self.arabicScore((merged.genres ?? []).joined())
                || (merged.genres?.isEmpty ?? true)
                    && !(preview.genres?.isEmpty ?? true) {
                merged.genres = preview.genres
            }
            if merged.poster == nil { merged.poster = preview.poster }
            if merged.background == nil {
                merged.background = preview.background
            }
            if merged.imdbID == nil {
                merged.imdbID = preview.resolvedIMDbID
            }
        }
        return merged
    }

    // MARK: Arabic scoring (item 21)

    /// Count of Arabic-script letters in a string.
    static func arabicScore(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { count, scalar in
            count + ((0x0600...0x06FF).contains(scalar.value)
                     || (0x0750...0x077F).contains(scalar.value)
                     || (0x08A0...0x08FF).contains(scalar.value)
                     ? 1 : 0)
        }
    }

    static func metaArabicScore(_ meta: MetaDetail) -> Int {
        arabicScore(meta.description ?? "") * 2
            + arabicScore(meta.name) * 3
            + arabicScore((meta.genres ?? []).joined())
            + videosArabicScore(meta.videos)
    }

    static func videosArabicScore(_ videos: [MetaVideo]?) -> Int {
        (videos ?? []).reduce(0) {
            $0 + arabicScore($1.displayTitle)
                + arabicScore($1.overview ?? $1.description ?? "")
        }
    }

    /// Richer cast wins: photos first, then roles, then count.
    static func castScore(_ credits: [MetaCastCredit]) -> Int {
        credits.reduce(0) {
            $0 + 1 + ($1.photoURL != nil ? 10 : 0)
                + ($1.role != nil ? 2 : 0)
        }
    }

    /// Merge two catalog copies of one title: Arabic name /
    /// description / genres win field-by-field, gaps fill
    /// from either (search + catalog dedupe).
    static func mergedPreview(_ base: MetaPreview,
                              _ other: MetaPreview)
        -> MetaPreview {
        var merged = base
        if arabicScore(other.name) > arabicScore(merged.name) {
            merged.name = other.name
            if let poster = other.poster { merged.poster = poster }
        }
        if arabicScore(other.description ?? "")
            > arabicScore(merged.description ?? "")
            || (merged.description?.isEmpty ?? true)
                && !(other.description?.isEmpty ?? true) {
            merged.description = other.description
        }
        if arabicScore((other.genres ?? []).joined())
            > arabicScore((merged.genres ?? []).joined())
            || (merged.genres?.isEmpty ?? true)
                && !(other.genres?.isEmpty ?? true) {
            merged.genres = other.genres
        }
        if merged.poster == nil { merged.poster = other.poster }
        if merged.background == nil {
            merged.background = other.background
        }
        if merged.logo == nil { merged.logo = other.logo }
        if merged.releaseInfo == nil {
            merged.releaseInfo = other.releaseInfo
        }
        if merged.year == nil { merged.year = other.year }
        if merged.imdbRating == nil {
            merged.imdbRating = other.imdbRating
        }
        if merged.runtime == nil { merged.runtime = other.runtime }
        if merged.certification == nil {
            merged.certification = other.certification
        }
        if merged.imdbID == nil { merged.imdbID = other.imdbID }
        if merged.sourceManifestURL == nil {
            merged.sourceManifestURL = other.sourceManifestURL
        }
        return merged
    }

    func streams(addon: InstalledAddon, type: String, videoID: String) async throws -> [AddonStream] {
        let url = resourceURL(addon: addon, resource: "stream", type: type, id: videoID)
        let response: StreamResponse = try await get(url)
        return response.streams
    }

    func subtitles(
        addon: InstalledAddon,
        type: String,
        id: String,
        extra: [String: String] = [:]
    ) async throws -> [AddonSubtitle] {
        let url = resourceURL(
            addon: addon, resource: "subtitles",
            type: type, id: id, extra: extra)
        let response: SubtitlesResponse = try await get(url)
        return response.subtitles
    }

    // MARK: Aggregation helpers

    /// Streams from every enabled add-on that declares the stream resource
    /// for this type/id (manifest top-level types/idPrefixes included —
    /// see AddonManifest decoding). Failures from individual add-ons are
    /// skipped so one broken add-on never blocks the rest.
    func allStreams(
        addons: [InstalledAddon],
        type: String,
        videoID: String
    ) async -> [(addon: InstalledAddon, streams: [AddonStream])] {
        // Parallel across add-ons (item 17), result order kept as
        // installed order, and each add-on's own stream order
        // (its filter/sort configuration) kept exactly as
        // returned — nothing here re-ranks. Cancellation
        // propagates to the group. The same add-on identity
        // (manifest URL) is queried once even if installed
        // twice; two add-ons that merely share a NAME are
        // distinct and both queried.
        var seenAddonIDs: Set<String> = []
        let candidates = addons.enumerated().filter { _, addon in
            addon.isEnabled
                && seenAddonIDs.insert(addon.id).inserted
                && (addon.manifest.resource(named: "stream")?
                    .matches(type: type, id: videoID) ?? false)
        }
        return await withTaskGroup(
            of: (Int, InstalledAddon, [AddonStream]).self
        ) { group in
            for (index, addon) in candidates {
                group.addTask {
                    let streams = (try? await self.streams(
                        addon: addon, type: type,
                        videoID: videoID)) ?? []
                    return (index, addon, streams)
                }
            }
            var collected: [(Int, InstalledAddon, [AddonStream])] = []
            for await result in group { collected.append(result) }
            return collected
                .sorted { $0.0 < $1.0 }
                .map { (addon: $0.1,
                        streams: Self.deduplicated($0.2)) }
                .filter { !$0.streams.isEmpty }
        }
    }

    /// Drops exact duplicate streams within one add-on's answer
    /// (same URL, or same infoHash+fileIdx — see
    /// `AddonStream.dedupKey`), keeping the first occurrence so
    /// the add-on's ordering is preserved.
    static func deduplicated(
        _ streams: [AddonStream]) -> [AddonStream] {
        var seen: Set<String> = []
        return streams.filter {
            seen.insert($0.dedupKey).inserted
        }
    }

    func allSubtitles(
        addons: [InstalledAddon],
        type: String,
        videoID: String
    ) async -> [AddonSubtitle] {
        let candidates = addons.enumerated().filter { _, addon in
            addon.isEnabled
                && (addon.manifest.resource(named: "subtitles")?
                    .matches(type: type, id: videoID) ?? false)
        }
        return await withTaskGroup(
            of: (Int, [AddonSubtitle]).self
        ) { group in
            for (index, addon) in candidates {
                group.addTask {
                    // Some subtitle add-ons require the videoID
                    // extra, others 404 on unknown extras: try
                    // with, fall back to plain on failure/empty.
                    var subs = (try? await self.subtitles(
                        addon: addon, type: type, id: videoID,
                        extra: ["videoID": videoID])) ?? []
                    if subs.isEmpty {
                        subs = (try? await self.subtitles(
                            addon: addon, type: type,
                            id: videoID)) ?? []
                    }
                    subs = subs.filter {
                        !$0.url.trimmingCharacters(
                            in: .whitespaces).isEmpty
                    }
                    for subIndex in subs.indices {
                        subs[subIndex].source = addon.manifest.name
                    }
                    return (index, subs)
                }
            }
            var collected: [(Int, [AddonSubtitle])] = []
            for await result in group { collected.append(result) }
            // Dedupe identical files offered by several
            // add-ons (same URL+language), first source wins.
            var seen = Set<String>()
            return collected.sorted { $0.0 < $1.0 }
                .flatMap { $0.1 }
                .filter {
                    seen.insert(
                        $0.url + "|" + $0.lang.lowercased()
                    ).inserted
                }
        }
    }

    /// Parallel search across every search-capable catalog of the
    /// enabled add-ons, deduped by meta id, installed order kept.
    /// SearchView should call this instead of looping catalogs
    /// sequentially (item 17).
    func search(addons: [InstalledAddon],
                term: String) async -> [MetaPreview] {
        var jobs: [(Int, InstalledAddon, AddonCatalog)] = []
        var order = 0
        for addon in addons where addon.isEnabled {
            for catalog in addon.manifest.catalogs ?? []
            where catalog.supportsSearch {
                jobs.append((order, addon, catalog))
                order += 1
            }
        }
        let perCatalog = await withTaskGroup(
            of: (Int, [MetaPreview]).self
        ) { group in
            for (index, addon, catalog) in jobs {
                group.addTask {
                    let items = (try? await self.catalog(
                        addon: addon, type: catalog.type,
                        catalogID: catalog.id,
                        extra: ["search": term])) ?? []
                    return (index, items)
                }
            }
            var collected: [(Int, [MetaPreview])] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.0 < $1.0 }
        }
        // Dedupe by id, but a later catalog's Arabic version of
        // the same title replaces an earlier English one
        // (item 21) instead of first-answer-wins.
        var indexByID: [String: Int] = [:]
        var found: [MetaPreview] = []
        for (_, items) in perCatalog {
            for item in items {
                if let index = indexByID[item.id] {
                    found[index] = Self.mergedPreview(
                        found[index], item)
                } else {
                    indexByID[item.id] = found.count
                    found.append(item)
                }
            }
        }
        return found
    }

    /// Parallel fetch of Home catalog rows: rowID -> items (capped
    /// per row). Rows whose add-on is missing/disabled or whose
    /// fetch fails are simply absent from the result, so callers
    /// keep previously loaded items instead of blanking the row
    /// (items 17/18).
    func catalogRows(addons: [InstalledAddon],
                     rows: [HomeRowConfig],
                     perRowCap: Int = 60)
        async -> [String: [MetaPreview]] {
        let jobs: [(HomeRowConfig, InstalledAddon)] = rows.compactMap {
            row in
            guard row.kind == .catalog,
                  let manifestURL = row.addonManifestURL,
                  row.catalogType != nil, row.catalogID != nil,
                  let addon = addons.first(where: {
                      $0.manifestURL == manifestURL && $0.isEnabled
                  }) else { return nil }
            return (row, addon)
        }
        return await withTaskGroup(
            of: (String, [MetaPreview]?).self
        ) { group in
            for (row, addon) in jobs {
                group.addTask {
                    guard let type = row.catalogType,
                          let catalogID = row.catalogID,
                          let items = try? await self.catalog(
                            addon: addon, type: type,
                            catalogID: catalogID) else {
                        return (row.id, nil)
                    }
                    return (row.id, Array(items.prefix(perRowCap)))
                }
            }
            var result: [String: [MetaPreview]] = [:]
            for await (rowID, items) in group {
                if let items { result[rowID] = items }
            }
            return result
        }
    }

    // MARK: URL building

    /// `/{resource}/{type}/{id}.json` or `/{resource}/{type}/{id}/{extraArgs}.json`
    /// where extraArgs is a query-stringified object, e.g. `search=…&skip=100`.
    func resourceURL(
        addon: InstalledAddon,
        resource: String,
        type: String,
        id: String,
        extra: [String: String] = [:]
    ) -> String {
        var url = resourceURL(
            base: addon.baseURL, resource: resource,
            type: type, id: id, extra: extra)
        // Config query baked into the manifest URL rides at
        // the end of every resource URL (see InstalledAddon).
        if let query = addon.urlQuery {
            url += "?" + query
        }
        return url
    }

    func resourceURL(
        base: String,
        resource: String,
        type: String,
        id: String,
        extra: [String: String] = [:]
    ) -> String {
        let encodedType = encodePathComponent(type)
        let encodedID = encodePathComponent(id)
        if extra.isEmpty {
            return "\(base)/\(resource)/\(encodedType)/\(encodedID).json"
        }
        let extraString = extra
            .sorted { $0.key < $1.key }
            .map { "\(encodePathComponent($0.key))=\(encodePathComponent($0.value))" }
            .joined(separator: "&")
        return "\(base)/\(resource)/\(encodedType)/\(encodedID)/\(extraString).json"
    }

    private func encodePathComponent(_ value: String) -> String {
        // IDs contain ':' (e.g. "tt123:1:2") which must survive; encode the rest.
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#&=")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    // MARK: Transport

    private func get<T: Decodable>(_ urlString: String) async throws -> T {
        guard let url = URL(string: urlString) else {
            throw ClientError.badURL(urlString)
        }
        var request = URLRequest(url: url)
        // Never serve a locally cached body: URLCache keyed by
        // URL alone returned the ENGLISH answer cached before
        // the language header/extra existed (or before the
        // add-on's config changed), so Arabic "never arrived"
        // for titles already opened once. Add-on answers are
        // small; correctness beats the cache here.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let acceptLanguage {
            request.setValue(acceptLanguage,
                             forHTTPHeaderField: "Accept-Language")
        }
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ClientError.httpStatus(http.statusCode, urlString)
        }
        guard !data.isEmpty else { throw ClientError.emptyResponse }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ClientError.badResponse(urlString)
        }
    }
}
