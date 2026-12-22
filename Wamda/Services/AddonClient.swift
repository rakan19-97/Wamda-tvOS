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

        var errorDescription: String? {
            switch self {
            case .badURL(let url): return "رابط غير صالح: \(url)"
            case .httpStatus(let code, let url): return "HTTP \(code) — \(url)"
            case .emptyResponse: return "استجابة فارغة من الإضافة"
            }
        }
    }

    // MARK: Manifest

    func fetchManifest(manifestURL: String) async throws -> AddonManifest {
        try await get(manifestURL)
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
        let url = resourceURL(
            base: addon.baseURL, resource: "catalog",
            type: type, id: catalogID, extra: extra)
        let response: CatalogResponse = try await get(url)
        return response.metas.map { meta in
            var copy = meta
            copy.sourceManifestURL = addon.manifestURL
            return copy
        }
    }

    func meta(addon: InstalledAddon, type: String, id: String) async throws -> MetaDetail {
        // Declared language surface: send the extra arg up front
        // with the add-on's own option spelling.
        if let preferredLanguage,
           let declared = addon.manifest.declaredLanguageValue(
               preferred: preferredLanguage) {
            let url = resourceURL(
                base: addon.baseURL, resource: "meta",
                type: type, id: id,
                extra: ["language": declared])
            if let response: MetaResponse = try? await get(url) {
                return response.meta
            }
            // Fall through to the plain request below.
        }
        let url = resourceURL(base: addon.baseURL, resource: "meta", type: type, id: id)
        let response: MetaResponse = try await get(url)
        var best = response.meta
        // Undeclared surface but a non-Arabic answer: the add-on
        // may still honour the extra arg or a language query
        // (both are how Stremio-ecosystem add-ons localize when
        // they don't declare it). Retry both, keep only a
        // strictly more-Arabic answer, ignore failures.
        guard let preferredLanguage,
              preferredLanguage.lowercased().hasPrefix("ar"),
              Self.arabicScore(best.name) == 0,
              Self.arabicScore(best.description ?? "") == 0
        else { return best }
        let extraURL = resourceURL(
            base: addon.baseURL, resource: "meta",
            type: type, id: id,
            extra: ["language": preferredLanguage])
        if let retry: MetaResponse = try? await get(extraURL),
           Self.metaArabicScore(retry.meta)
               > Self.metaArabicScore(best) {
            best = retry.meta
        }
        if Self.arabicScore(best.description ?? "") == 0 {
            let queryURL = url + "?language=\(preferredLanguage)"
            if let retry: MetaResponse = try? await get(queryURL),
               Self.metaArabicScore(retry.meta)
                   > Self.metaArabicScore(best) {
                best = retry.meta
            }
        }
        return best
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
        let candidates = addons.filter { addon in
            addon.isEnabled
                && (addon.manifest.resource(named: "meta")?
                    .matches(type: type, id: id) ?? false)
        }
        guard !candidates.isEmpty else { return nil }
        let fetched = await withTaskGroup(
            of: (Int, MetaDetail?).self
        ) { group in
            for (index, addon) in candidates.enumerated() {
                group.addTask {
                    (index, try? await self.meta(
                        addon: addon, type: type, id: id))
                }
            }
            var collected: [(Int, MetaDetail?)] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.0 < $1.0 }
                .compactMap { $0.1 }
        }
        guard var merged = fetched.max(by: {
            Self.metaArabicScore($0) < Self.metaArabicScore($1)
        }) else { return nil }
        // Field-level Arabic preference over the base answer.
        for other in fetched {
            if Self.arabicScore(other.name)
                > Self.arabicScore(merged.name) {
                merged.name = other.name
                // Poster/logo usually carry the localized title
                // art with the Arabic name; take them together.
                if let poster = other.poster { merged.poster = poster }
                if let logo = other.logo { merged.logo = logo }
                if let background = other.background {
                    merged.background = background
                }
            }
            if Self.arabicScore(other.description ?? "")
                > Self.arabicScore(merged.description ?? "") {
                merged.description = other.description
            }
            if Self.arabicScore((other.genres ?? []).joined())
                > Self.arabicScore((merged.genres ?? []).joined()) {
                merged.genres = other.genres
            }
            if Self.videosArabicScore(other.videos)
                > Self.videosArabicScore(merged.videos) {
                merged.videos = other.videos
            }
            if Self.castScore(other.castCredits)
                > Self.castScore(merged.castCredits) {
                merged.castCredits = other.castCredits
                merged.cast = other.cast
                merged.director = other.director
            }
            // Fill gaps from any answer, Arabic or not.
            if merged.poster == nil { merged.poster = other.poster }
            if merged.background == nil {
                merged.background = other.background
            }
            if merged.logo == nil { merged.logo = other.logo }
            if merged.description == nil {
                merged.description = other.description
            }
            if merged.genres == nil { merged.genres = other.genres }
            if merged.videos == nil { merged.videos = other.videos }
            if merged.recommendations == nil {
                merged.recommendations = other.recommendations
            }
            if merged.imdbRating == nil {
                merged.imdbRating = other.imdbRating
            }
            if merged.imdbID == nil { merged.imdbID = other.imdbID }
            if merged.runtime == nil { merged.runtime = other.runtime }
            if merged.releaseInfo == nil {
                merged.releaseInfo = other.releaseInfo
            }
            if merged.certification == nil {
                merged.certification = other.certification
            }
        }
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
                > Self.arabicScore(merged.description ?? "") {
                merged.description = preview.description
            }
            if Self.arabicScore((preview.genres ?? []).joined())
                > Self.arabicScore((merged.genres ?? []).joined()) {
                merged.genres = preview.genres
            }
            if merged.poster == nil { merged.poster = preview.poster }
            if merged.background == nil {
                merged.background = preview.background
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

    func streams(addon: InstalledAddon, type: String, videoID: String) async throws -> [AddonStream] {
        let url = resourceURL(base: addon.baseURL, resource: "stream", type: type, id: videoID)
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
            base: addon.baseURL, resource: "subtitles",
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
                    var subs = (try? await self.subtitles(
                        addon: addon, type: type, id: videoID,
                        extra: ["videoID": videoID])) ?? []
                    for subIndex in subs.indices {
                        subs[subIndex].source = addon.manifest.name
                    }
                    return (index, subs)
                }
            }
            var collected: [(Int, [AddonSubtitle])] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.0 < $1.0 }
                .flatMap { $0.1 }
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
                    let existing = found[index]
                    let newScore = Self.arabicScore(item.name)
                        + Self.arabicScore(item.description ?? "")
                    let oldScore = Self.arabicScore(existing.name)
                        + Self.arabicScore(existing.description ?? "")
                    if newScore > oldScore {
                        found[index] = item
                    }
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
        return try JSONDecoder().decode(T.self, from: data)
    }
}
