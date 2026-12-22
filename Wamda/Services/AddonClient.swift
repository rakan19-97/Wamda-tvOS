import Foundation

/// Generic client for the Stremio add-on protocol (HTTP transport).
/// Spec: https://stremio.github.io/stremio-addon-sdk/protocol.html
///
/// Wamda ships with no add-ons. Every request here goes to a base URL the
/// user imported themselves.
struct AddonClient {
    var session: URLSession = .shared
    /// Preferred metadata language. Passed as the `language`
    /// extra ONLY to catalogs that declare a `language` extra
    /// (the protocol-allowed route); add-ons that bake language
    /// into their manifest URL config (AIOMetadata etc.) already
    /// return Arabic from that config. Unknown extras are never
    /// sent blindly — some add-ons 404 on them, which would blank
    /// catalogs (item 18/36).
    var preferredLanguage: String? = "ar"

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
           let catalog = addon.manifest.catalogs?.first(where: {
               $0.type == type && $0.id == catalogID
           }),
           catalog.extra?.contains(where: {
               $0.name == "language"
           }) == true {
            extra["language"] = preferredLanguage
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
        let url = resourceURL(base: addon.baseURL, resource: "meta", type: type, id: id)
        let response: MetaResponse = try await get(url)
        return response.meta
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
    /// for this type/id. Failures from individual add-ons are skipped so one
    /// broken add-on never blocks the rest.
    func allStreams(
        addons: [InstalledAddon],
        type: String,
        videoID: String
    ) async -> [(addon: InstalledAddon, streams: [AddonStream])] {
        // Parallel across add-ons (item 17), result order kept as
        // installed order. Cancellation propagates to the group.
        let candidates = addons.enumerated().filter { _, addon in
            addon.isEnabled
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
                .filter { !$0.2.isEmpty }
                .sorted { $0.0 < $1.0 }
                .map { (addon: $0.1, streams: $0.2) }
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
        var seen = Set<String>()
        var found: [MetaPreview] = []
        for (_, items) in perCatalog {
            for item in items where seen.insert(item.id).inserted {
                found.append(item)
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
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ClientError.httpStatus(http.statusCode, urlString)
        }
        guard !data.isEmpty else { throw ClientError.emptyResponse }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
