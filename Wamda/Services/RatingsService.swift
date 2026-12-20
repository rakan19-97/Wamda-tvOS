import Foundation

/// One rating from one source, shown in the detail-page ratings row
/// above the synopsis. Scores are never fabricated: a source with no
/// data is simply hidden.
struct TitleRating: Codable, Identifiable, Hashable {
    enum Source: String, Codable {
        case imdb, trakt, tmdb, rottenTomatoes, metacritic
        var label: String {
            switch self {
            case .imdb: return "IMDb"
            case .trakt: return "Trakt"
            case .tmdb: return "TMDB"
            case .rottenTomatoes: return "Rotten Tomatoes"
            case .metacritic: return "Metacritic"
            }
        }
        var symbol: String {
            switch self {
            case .imdb: return "star.fill"
            case .trakt: return "heart.fill"
            case .tmdb: return "film.fill"
            case .rottenTomatoes: return "leaf.fill"
            case .metacritic: return "chart.bar.fill"
            }
        }
    }
    var source: Source
    /// Display text, normalized per source (IMDb /10, RT %, …).
    var display: String
    var id: String { source.rawValue }
}

/// Multi-source ratings: IMDb from add-on meta, Trakt community,
/// TMDB vote average (user token), Rotten Tomatoes + Metacritic via
/// OMDb (user-supplied key in Keychain; no embedded key). Cached per
/// title for 7 days in UserDefaults.
enum RatingsService {
    private struct CacheEntry: Codable {
        var ratings: [TitleRating]
        var fetchedAt: Double
    }
    private static let cacheKey = "wamda.ratingsCache"
    private static let maxAge: Double = 7 * 24 * 3600

    @MainActor
    static func ratings(for meta: MetaDetail,
                        store: AppStore) async -> [TitleRating] {
        let settings = store.settings
        var result: [TitleRating] = []

        if settings.showIMDbRating, let rating = meta.imdbRating {
            result.append(TitleRating(
                source: .imdb,
                display: String(format: "%.1f/10", rating.value)))
        }

        let cacheID = "\(meta.type):\(meta.id)"
        var cached = loadCache()[cacheID]
        if let entry = cached,
           Date().timeIntervalSince1970 - entry.fetchedAt > maxAge {
            cached = nil
        }
        var remote = cached?.ratings ?? []
        if cached == nil {
            remote = await fetchRemote(meta: meta, store: store)
            if !remote.isEmpty {
                var all = loadCache()
                all[cacheID] = CacheEntry(
                    ratings: remote,
                    fetchedAt: Date().timeIntervalSince1970)
                if all.count > 300 {
                    all = Dictionary(uniqueKeysWithValues:
                        all.sorted { $0.value.fetchedAt > $1.value.fetchedAt }
                            .prefix(300).map { ($0.key, $0.value) })
                }
                saveCache(all)
            }
        }
        for rating in remote {
            let enabled: Bool
            switch rating.source {
            case .imdb: enabled = false // handled from meta above
            case .trakt: enabled = settings.showTraktRating
            case .tmdb: enabled = settings.showTMDBRating
            case .rottenTomatoes:
                enabled = settings.showRottenTomatoesRating
            case .metacritic: enabled = settings.showMetacriticRating
            }
            if enabled { result.append(rating) }
        }
        let order: [TitleRating.Source] = [
            .imdb, .rottenTomatoes, .metacritic, .trakt, .tmdb]
        return result.sorted {
            (order.firstIndex(of: $0.source) ?? 9)
                < (order.firstIndex(of: $1.source) ?? 9)
        }
    }

    @MainActor
    private static func fetchRemote(meta: MetaDetail,
                                    store: AppStore) async
        -> [TitleRating] {
        var result: [TitleRating] = []
        if let percent = await store.trakt.fetchCommunityRating(
            metaID: meta.id, type: meta.type) {
            result.append(TitleRating(
                source: .trakt,
                display: "\(Int(percent.rounded()))%"))
        }
        if let vote = await tmdbVote(meta: meta) {
            result.append(TitleRating(
                source: .tmdb,
                display: String(format: "%.1f/10", vote)))
        }
        result.append(contentsOf: await omdbRatings(meta: meta))
        return result
    }

    // MARK: TMDB (user token from Keychain; Bearer read token or v3 key)

    private static func tmdbVote(meta: MetaDetail) async -> Double? {
        guard let token = KeychainStore.load(
                KeychainStore.Keys.tmdbToken),
              !token.isEmpty else { return nil }
        let kind = meta.type == "series" ? "tv" : "movie"
        var tmdbID: Int?
        if meta.id.hasPrefix("tmdb:") {
            tmdbID = Int(meta.id.dropFirst(5))
        } else if meta.id.hasPrefix("tt") {
            // Resolve IMDb -> TMDB via /find.
            if let json = await tmdbGET(
                path: "/find/\(meta.id)?external_source=imdb_id",
                token: token) {
                let key = meta.type == "series"
                    ? "tv_results" : "movie_results"
                let first = (json[key] as? [[String: Any]])?.first
                tmdbID = (first?["id"] as? NSNumber)?.intValue
                if let vote = (first?["vote_average"] as? NSNumber)?
                    .doubleValue, vote > 0 {
                    return vote
                }
            }
        }
        guard let tmdbID,
              let json = await tmdbGET(
                path: "/\(kind)/\(tmdbID)", token: token),
              let vote = (json["vote_average"] as? NSNumber)?
                .doubleValue, vote > 0 else { return nil }
        return vote
    }

    private static func tmdbGET(path: String, token: String) async
        -> [String: Any]? {
        var urlString = "https://api.themoviedb.org/3\(path)"
        var request: URLRequest
        if token.count > 40 {
            // v4 read access token.
            guard let url = URL(string: urlString) else { return nil }
            request = URLRequest(url: url)
            request.setValue("Bearer \(token)",
                             forHTTPHeaderField: "Authorization")
        } else {
            urlString += (path.contains("?") ? "&" : "?")
                + "api_key=\(token)"
            guard let url = URL(string: urlString) else { return nil }
            request = URLRequest(url: url)
        }
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared
                .data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        return json
    }

    // MARK: OMDb (Rotten Tomatoes + Metacritic; user key, Keychain)

    private static func omdbRatings(meta: MetaDetail) async
        -> [TitleRating] {
        guard meta.id.hasPrefix("tt"),
              let key = KeychainStore.load(
                KeychainStore.Keys.omdbAPIKey),
              !key.isEmpty,
              let encoded = key.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string:
                "https://www.omdbapi.com/?i=\(meta.id)&apikey=\(encoded)")
        else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared
                .data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return [] }
        var result: [TitleRating] = []
        for entry in (json["Ratings"] as? [[String: Any]]) ?? [] {
            guard let source = entry["Source"] as? String,
                  let value = entry["Value"] as? String else { continue }
            if source == "Rotten Tomatoes" {
                result.append(TitleRating(
                    source: .rottenTomatoes, display: value))
            } else if source == "Metacritic" {
                result.append(TitleRating(
                    source: .metacritic, display: value))
            }
        }
        if !result.contains(where: { $0.source == .metacritic }),
           let metascore = json["Metascore"] as? String,
           metascore != "N/A" {
            result.append(TitleRating(
                source: .metacritic, display: "\(metascore)/100"))
        }
        return result
    }

    // MARK: Cache

    private static func loadCache() -> [String: CacheEntry] {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let decoded = try? JSONDecoder().decode(
                [String: CacheEntry].self, from: data) else { return [:] }
        return decoded
    }

    private static func saveCache(_ cache: [String: CacheEntry]) {
        if let data = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }
}
