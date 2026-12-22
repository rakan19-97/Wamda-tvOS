import Foundation
import CryptoKit

/// One rating from one source, shown in the detail-page ratings row
/// above the synopsis. Scores are never fabricated: a source with no
/// data is simply hidden.
struct TitleRating: Codable, Identifiable, Hashable, Sendable {
    enum Source: String, Codable, Sendable {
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
        static var allCasesForSignature: [Source] {
            [.imdb, .rottenTomatoes, .metacritic, .trakt, .tmdb]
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

/// Multi-source ratings, linked + enabled only:
/// - IMDb: add-on meta first; OMDb fills it when the meta has none.
///   (IMDb has no free public API key for apps — OMDb is the route,
///   explained plainly in Settings.)
/// - Rotten Tomatoes + Metacritic: via the same OMDb key.
/// - Trakt: community rating, only when the Trakt account is linked.
/// - TMDB: vote average with the user's token (Keychain).
/// A source that is disabled or not linked is never fetched and
/// never shown. Cached per title for 7 days; the cache key carries
/// the linked-services signature, so linking a key/account later
/// refetches instead of serving a stale partial row.
enum RatingsService {
    private struct CacheEntry: Codable {
        var ratings: [TitleRating]
        var fetchedAt: Double
        /// False when some linked+enabled source did not answer
        /// (timeout/error): such an entry expires in minutes,
        /// not days. Older entries decode as complete.
        var complete: Bool = true
        enum CodingKeys: String, CodingKey {
            case ratings, fetchedAt, complete
        }
        init(ratings: [TitleRating], fetchedAt: Double,
             complete: Bool = true) {
            self.ratings = ratings
            self.fetchedAt = fetchedAt
            self.complete = complete
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ratings = try c.decode([TitleRating].self,
                                   forKey: .ratings)
            fetchedAt = try c.decode(Double.self,
                                     forKey: .fetchedAt)
            complete = try c.decodeIfPresent(
                Bool.self, forKey: .complete) ?? true
        }
    }
    private static let cacheKey = "wamda.ratingsCache"
    /// Complete entries: 48 h, instant on revisit.
    private static let maxAge: Double = 48 * 3600
    /// Partial/empty entries: 30 min. The old code cached a
    /// partial row (one source timed out, the rest answered)
    /// for the full 48 h, hiding the missing source for two
    /// days; and never cached an empty row at all, refetching
    /// every source on every open of an unrated title.
    private static let partialMaxAge: Double = 30 * 60
    /// Serializes cache read-modify-write: concurrent detail
    /// opens used to overwrite each other's entries.
    private static let cacheLock = NSLock()

    /// Which services are currently linked (key/account present).
    @MainActor
    static func isLinked(_ source: TitleRating.Source,
                         store: AppStore) -> Bool {
        switch source {
        case .imdb, .rottenTomatoes, .metacritic:
            return KeychainStore.load(
                KeychainStore.Keys.omdbAPIKey) != nil
        case .tmdb:
            return KeychainStore.load(
                KeychainStore.Keys.tmdbToken) != nil
        case .trakt:
            return store.trakt.isConnected
        }
    }

    /// Cache signature (item 33 root cause): linked state alone
    /// was not enough — a row cached while RT/Metacritic were
    /// toggled OFF (so never fetched) kept serving that partial
    /// row after they were switched on, and swapping an API key
    /// changed nothing. The signature now covers linked + enabled
    /// + a fingerprint of each key (hash only, never the key).
    @MainActor
    private static func linkedSignature(store: AppStore) -> String {
        let settings = store.settings
        let linked = TitleRating.Source.allCasesForSignature
            .map { isLinked($0, store: store) ? "1" : "0" }
            .joined()
        let enabled = [
            settings.showIMDbRating, settings.showRottenTomatoesRating,
            settings.showMetacriticRating, settings.showTraktRating,
            settings.showTMDBRating
        ].map { $0 ? "1" : "0" }.joined()
        return "v2|\(linked)|\(enabled)|"
            + fingerprint(KeychainStore.Keys.omdbAPIKey) + "|"
            + fingerprint(KeychainStore.Keys.tmdbToken)
    }

    private static func fingerprint(_ keychainKey: String) -> String {
        guard let value = KeychainStore.load(keychainKey),
              !value.isEmpty else { return "-" }
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.prefix(4)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Drop cached ratings (key saved/removed in Settings) so the
    /// boxes immediately reflect the new linked state.
    static func clearCache() {
        cacheLock.lock()
        UserDefaults.standard.removeObject(forKey: cacheKey)
        cacheLock.unlock()
    }

    @MainActor
    static func ratings(for meta: MetaDetail,
                        store: AppStore) async -> [TitleRating] {
        let settings = store.settings
        var result: [TitleRating] = []

        // Canonical identity: the same title reached via a
        // tmdb: catalog id and via its tt… id shares one entry
        // instead of fetching (and caching) twice.
        let identity = meta.resolvedIMDbID ?? meta.id
        let cacheID = "\(meta.type):\(identity)|"
            + linkedSignature(store: store)
        var cached = loadCache()[cacheID]
        if let entry = cached {
            let age = Date().timeIntervalSince1970 - entry.fetchedAt
            let limit = entry.complete && !entry.ratings.isEmpty
                ? maxAge : partialMaxAge
            if age > limit { cached = nil }
        }
        var remote = cached?.ratings ?? []
        if cached == nil {
            let expected = expectedSources(store: store)
            remote = await fetchRemote(meta: meta, store: store)
            // Complete = every linked+enabled remote source
            // answered. IMDb may legitimately come from meta
            // alone, so it never makes an entry partial.
            let answered = Set(remote.map(\.source))
            let complete = expected
                .subtracting([.imdb])
                .isSubset(of: answered)
            cacheLock.lock()
            var all = loadCache()
            all[cacheID] = CacheEntry(
                ratings: remote,
                fetchedAt: Date().timeIntervalSince1970,
                complete: complete)
            if all.count > 300 {
                all = Dictionary(uniqueKeysWithValues:
                    all.sorted { $0.value.fetchedAt > $1.value.fetchedAt }
                        .prefix(300).map { ($0.key, $0.value) })
            }
            saveCache(all)
            cacheLock.unlock()
        }

        // IMDb: add-on meta wins; OMDb fills the gap when linked.
        if settings.showIMDbRating {
            if let rating = meta.imdbRating,
               rating.value > 0, rating.value <= 10 {
                result.append(TitleRating(
                    source: .imdb,
                    display: String(format: "%.1f/10",
                                    rating.value)))
            } else if let omdb = remote.first(
                        where: { $0.source == .imdb }) {
                result.append(omdb)
            }
        }
        for rating in remote where rating.source != .imdb {
            let enabled: Bool
            switch rating.source {
            case .imdb: enabled = false // handled above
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

    /// Remote sources that are linked AND enabled right now —
    /// the set a fetch is expected to answer for.
    @MainActor
    private static func expectedSources(store: AppStore)
        -> Set<TitleRating.Source> {
        let settings = store.settings
        var expected: Set<TitleRating.Source> = []
        if settings.showIMDbRating { expected.insert(.imdb) }
        if settings.showRottenTomatoesRating,
           isLinked(.rottenTomatoes, store: store) {
            expected.insert(.rottenTomatoes)
        }
        if settings.showMetacriticRating,
           isLinked(.metacritic, store: store) {
            expected.insert(.metacritic)
        }
        if settings.showTraktRating, store.trakt.isConnected {
            expected.insert(.trakt)
        }
        if settings.showTMDBRating,
           isLinked(.tmdb, store: store) {
            expected.insert(.tmdb)
        }
        return expected
    }

    @MainActor
    private static func fetchRemote(meta: MetaDetail,
                                    store: AppStore) async
        -> [TitleRating] {
        let settings = store.settings
        let traktConnected = store.trakt.isConnected
        // Only fetch linked + enabled services, in parallel.
        // Trakt accepts tmdb: ids too, so pass the meta id; OMDb
        // needs an IMDb id, resolved from imdb_id / tt… id / TMDB
        // external_ids (item 33: tmdb-keyed titles previously got
        // no RT/Metacritic at all).
        async let traktRating: TitleRating? = {
            guard settings.showTraktRating, traktConnected,
                  let percent = await store.trakt
                    .fetchCommunityRating(metaID: meta.id,
                                          type: meta.type)
            else { return nil }
            return TitleRating(
                source: .trakt,
                display: "\(Int(percent.rounded()))%")
        }()
        async let tmdbRating: TitleRating? = {
            guard settings.showTMDBRating,
                  let vote = await tmdbVote(meta: meta)
            else { return nil }
            return TitleRating(
                source: .tmdb,
                display: String(format: "%.1f/10", vote))
        }()
        async let omdb: [TitleRating] = {
            // No OMDb key = no OMDb fetch, and crucially no
            // TMDB external_ids lookup just to resolve an id
            // nobody will use (that request blocked the row).
            guard settings.showIMDbRating
                    || settings.showRottenTomatoesRating
                    || settings.showMetacriticRating,
                  let key = KeychainStore.load(
                    KeychainStore.Keys.omdbAPIKey), !key.isEmpty,
                  let imdbID = await resolvedIMDbID(meta: meta)
            else { return [] }
            return await omdbRatings(imdbID: imdbID)
        }()
        var result: [TitleRating] = []
        if let traktRating = await traktRating {
            result.append(traktRating)
        }
        if let tmdbRating = await tmdbRating {
            result.append(tmdbRating)
        }
        result.append(contentsOf: await omdb)
        return result
    }

    /// IMDb id for OMDb: explicit imdb_id, tt… meta id, or TMDB
    /// external_ids for tmdb:… titles (needs the TMDB token).
    private static func resolvedIMDbID(meta: MetaDetail) async
        -> String? {
        if let imdbID = meta.resolvedIMDbID { return imdbID }
        guard meta.id.hasPrefix("tmdb:"),
              let tmdbID = Int(meta.id.dropFirst(5)),
              let token = KeychainStore.load(
                KeychainStore.Keys.tmdbToken), !token.isEmpty
        else { return nil }
        let kind = meta.type == "series" ? "tv" : "movie"
        let json = await tmdbGET(
            path: "/\(kind)/\(tmdbID)/external_ids", token: token)
        let imdbID = json?["imdb_id"] as? String
        return (imdbID?.hasPrefix("tt") == true) ? imdbID : nil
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
        request.timeoutInterval = 8
        guard let (data, response) = try? await URLSession.shared
                .data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        return json
    }

    // MARK: OMDb (Rotten Tomatoes + Metacritic; user key, Keychain)

    private static func omdbRatings(imdbID: String) async
        -> [TitleRating] {
        guard imdbID.hasPrefix("tt"),
              let key = KeychainStore.load(
                KeychainStore.Keys.omdbAPIKey),
              !key.isEmpty,
              let encoded = key.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string:
                "https://www.omdbapi.com/?i=\(imdbID)&apikey=\(encoded)")
        else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let (data, response) = try? await URLSession.shared
                .data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              (json["Response"] as? String) != "False"
        else { return [] }
        var result: [TitleRating] = []
        for entry in (json["Ratings"] as? [[String: Any]]) ?? [] {
            guard let source = entry["Source"] as? String,
                  let value = entry["Value"] as? String,
                  value != "N/A", !value.isEmpty else { continue }
            if source == "Internet Movie Database" {
                // OMDb value looks like "8.8/10".
                result.append(TitleRating(
                    source: .imdb, display: value))
            } else if source == "Rotten Tomatoes" {
                result.append(TitleRating(
                    source: .rottenTomatoes, display: value))
            } else if source == "Metacritic" {
                result.append(TitleRating(
                    source: .metacritic, display: value))
            }
        }
        if !result.contains(where: { $0.source == .imdb }),
           let imdb = json["imdbRating"] as? String,
           imdb != "N/A" {
            result.append(TitleRating(
                source: .imdb, display: "\(imdb)/10"))
        }
        if !result.contains(where: { $0.source == .metacritic }),
           let metascore = json["Metascore"] as? String,
           metascore != "N/A" {
            result.append(TitleRating(
                source: .metacritic, display: "\(metascore)/100"))
        }
        return result
    }

    // MARK: Connection tests (Settings -> Rating Sources)

    enum TestResult: Sendable {
        case ok(String)       // detail, e.g. a sample rating
        case notLinked
        case failed(String)   // plain-language reason
    }

    /// OMDb key test against a well-known title (The Shawshank
    /// Redemption, tt0111161): proves IMDb/RT/Metacritic route.
    static func testOMDb() async -> TestResult {
        guard let key = KeychainStore.load(
                KeychainStore.Keys.omdbAPIKey), !key.isEmpty else {
            return .notLinked
        }
        guard let encoded = key.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string:
                "https://www.omdbapi.com/?i=tt0111161&apikey=\(encoded)")
        else { return .failed("bad key format") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared
                .data(for: request) else {
            return .failed("network")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            return .failed("HTTP \(status)")
        }
        if (json["Response"] as? String) == "False" {
            return .failed(json["Error"] as? String
                           ?? "OMDb rejected the key")
        }
        let imdb = json["imdbRating"] as? String ?? "?"
        return .ok("IMDb \(imdb)/10")
    }

    /// TMDB token test: /configuration with the saved token/key.
    static func testTMDB() async -> TestResult {
        guard let token = KeychainStore.load(
                KeychainStore.Keys.tmdbToken), !token.isEmpty else {
            return .notLinked
        }
        if await tmdbGET(path: "/configuration", token: token) != nil {
            return .ok("TMDB")
        }
        return .failed("TMDB rejected the token")
    }

    /// Trakt test: linked account + a live community-rating fetch.
    @MainActor
    static func testTrakt(store: AppStore) async -> TestResult {
        guard store.trakt.isConnected else { return .notLinked }
        if let percent = await store.trakt.fetchCommunityRating(
            metaID: "tt0111161", type: "movie") {
            return .ok("Trakt \(Int(percent.rounded()))%")
        }
        return .failed("Trakt did not answer")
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
