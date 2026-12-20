import Foundation

/// Generic client for the Stremio add-on protocol (HTTP transport).
/// Spec: https://stremio.github.io/stremio-addon-sdk/protocol.html
///
/// Wamda ships with no add-ons. Every request here goes to a base URL the
/// user imported themselves.
struct AddonClient {
    var session: URLSession = .shared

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
        var results: [(InstalledAddon, [AddonStream])] = []
        for addon in addons where addon.isEnabled {
            guard let resource = addon.manifest.resource(named: "stream"),
                  resource.matches(type: type, id: videoID) else { continue }
            if let streams = try? await streams(addon: addon, type: type, videoID: videoID),
               !streams.isEmpty {
                results.append((addon, streams))
            }
        }
        return results
    }

    func allSubtitles(
        addons: [InstalledAddon],
        type: String,
        videoID: String
    ) async -> [AddonSubtitle] {
        var results: [AddonSubtitle] = []
        for addon in addons where addon.isEnabled {
            guard let resource = addon.manifest.resource(named: "subtitles"),
                  resource.matches(type: type, id: videoID) else { continue }
            if var subs = try? await subtitles(
                addon: addon, type: type, id: videoID,
                extra: ["videoID": videoID]) {
                for index in subs.indices {
                    subs[index].source = addon.manifest.name
                }
                results.append(contentsOf: subs)
            }
        }
        return results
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
