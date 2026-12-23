import Foundation
import CryptoKit

/// Discovery extras for the detail page and Home preview:
/// cast & crew (طاقم العمل), similar titles (قد يعجبك أيضًا),
/// a person's works, Arabic-subtitle availability, and trailer
/// lookup for poster-focus preview.
///
/// Data honesty: add-on meta usually carries cast/director *names*
/// only. Photos/roles and person filmographies come from TMDB when
/// the user saved a TMDB token (Keychain, Sync section) and the
/// title id maps (tmdb:… or IMDb via /find). Without that, cast
/// shows names with placeholders and a person's works fall back to
/// searching the user's add-on catalogs by name. Nothing is invented.
enum DiscoveryService {

    // MARK: Cast & crew

    /// Source-first, photos always: add-on credits win when
    /// they carry photos; any missing photo/role/person-id is
    /// filled from TMDB (user key) by name; name-only
    /// placeholders are the LAST resort, only when neither the
    /// source nor TMDB produced a photo. (The old code returned
    /// name-only source credits immediately, so the TMDB
    /// fallback never ran for Cinemeta-style metas.)
    @MainActor
    static func cast(for detail: MetaDetail) async -> [PersonCredit] {
        var people = detail.castCredits.map(PersonCredit.init)
        if people.isEmpty {
            for name in detail.director?.values ?? [] {
                people.append(PersonCredit(
                    name: name, role: "إخراج", isDirector: true))
            }
            for name in detail.cast?.values ?? [] {
                people.append(PersonCredit(name: name, role: nil))
            }
        }
        people = sanitizedPeople(people)
        let needsPhotos = people.isEmpty
            || people.contains { $0.photoURL == nil }
        guard needsPhotos,
              let tmdb = await tmdbCredits(for: detail),
              !tmdb.isEmpty else { return people }
        if people.isEmpty { return sanitizedPeople(tmdb) }
        // Fill gaps by (case-insensitive) name, keep source
        // order/spelling; TMDB-only people append after.
        var byName: [String: PersonCredit] = [:]
        for person in tmdb {
            byName[person.name.lowercased()] = person
        }
        var seen = Set<String>()
        for index in people.indices {
            let key = people[index].name.lowercased()
            seen.insert(key)
            guard let match = byName[key] else { continue }
            if people[index].photoURL == nil {
                people[index].photoURL = match.photoURL
            }
            if people[index].role == nil
                || people[index].role == "إخراج" {
                if let role = match.role, !match.isDirector {
                    people[index].role = role
                }
            }
            if people[index].tmdbPersonID == nil {
                people[index].tmdbPersonID = match.tmdbPersonID
            }
        }
        for person in tmdb
        where !seen.contains(person.name.lowercased()) {
            people.append(person)
        }
        // Directors first, then cast in source/TMDB order.
        return sanitizedPeople(
            people.filter(\.isDirector)
                + people.filter { !$0.isDirector })
    }

    private static func tmdbCredits(for detail: MetaDetail) async
        -> [PersonCredit]? {
        guard let token = tmdbToken(),
              let tmdbID = await resolveTMDBID(
                metaID: detail.resolvedIMDbID ?? detail.id,
                type: detail.type, token: token)
        else { return nil }
        let kind = detail.type == "series" ? "tv" : "movie"
        // Series: aggregate_credits carries the full cast with
        // roles[]; plain /credits on TV is often near-empty.
        let endpoint = kind == "tv"
            ? "aggregate_credits" : "credits"
        guard let json = await tmdbGET(
            path: "/\(kind)/\(tmdbID)/\(endpoint)", token: token)
        else { return nil }
        func jobs(_ member: [String: Any]) -> [String] {
            if let job = member["job"] as? String { return [job] }
            return (member["jobs"] as? [[String: Any]] ?? [])
                .compactMap { $0["job"] as? String }
        }
        func character(_ member: [String: Any]) -> String? {
            if let value = member["character"] as? String,
               !value.isEmpty { return value }
            let roles = member["roles"] as? [[String: Any]] ?? []
            return roles.first?["character"] as? String
        }
        var people: [PersonCredit] = []
        for member in (json["crew"] as? [[String: Any]] ?? [])
            .prefix(200)
        where jobs(member).contains("Director") {
            guard let name = member["name"] as? String else { continue }
            people.append(PersonCredit(
                name: name, role: "إخراج",
                photoURL: profileURL(member["profile_path"] as? String),
                tmdbPersonID: (member["id"] as? NSNumber)?.intValue,
                isDirector: true))
        }
        for member in (json["cast"] as? [[String: Any]] ?? []).prefix(18) {
            guard let name = member["name"] as? String else { continue }
            people.append(PersonCredit(
                name: name,
                role: character(member),
                photoURL: profileURL(member["profile_path"] as? String),
                tmdbPersonID: (member["id"] as? NSNumber)?.intValue))
        }
        return people
    }

    /// Cap/dedupe credits and drop non-https photo URLs:
    /// add-on/TMDB payloads are untrusted input rendered
    /// directly as images.
    private static func sanitizedPeople(
        _ people: [PersonCredit]) -> [PersonCredit] {
        var seen = Set<String>()
        var result: [PersonCredit] = []
        for var person in people {
            person.name = String(
                person.name.trimmingCharacters(
                    in: .whitespacesAndNewlines).prefix(120))
            guard !person.name.isEmpty,
                  seen.insert(person.name.lowercased())
                      .inserted else { continue }
            if let role = person.role {
                person.role = String(role.prefix(120))
            }
            if let photo = person.photoURL,
               !SecretRedactor.isAcceptableWebURL(
                   photo, requireHTTPS: true) {
                person.photoURL = nil
            }
            if let id = person.tmdbPersonID,
               !(1...999_999_999).contains(id) {
                person.tmdbPersonID = nil
            }
            result.append(person)
            if result.count >= 40 { break }
        }
        return result
    }

    // MARK: Similar titles (قد يعجبك أيضًا)

    @MainActor
    static func similar(for detail: MetaDetail,
                        store: AppStore) async -> [MetaPreview] {
        // Kids isolation applies to every similar source,
        // not just catalog search.
        if let recs = detail.recommendations, !recs.isEmpty {
            return Array(store.kidsFiltered(
                recs.filter { $0.id != detail.id }).prefix(20))
        }
        if let tmdb = await tmdbSimilar(for: detail), !tmdb.isEmpty {
            return store.kidsFiltered(tmdb)
        }
        return store.kidsFiltered(
            await genreMatched(for: detail, store: store))
    }

    private static func tmdbSimilar(for detail: MetaDetail) async
        -> [MetaPreview]? {
        guard let token = tmdbToken(),
              let tmdbID = await resolveTMDBID(
                metaID: detail.id, type: detail.type, token: token)
        else { return nil }
        let kind = detail.type == "series" ? "tv" : "movie"
        for endpoint in ["recommendations", "similar"] {
            guard let json = await tmdbGET(
                path: "/\(kind)/\(tmdbID)/\(endpoint)", token: token,
                language: "ar-SA"),
                  let results = json["results"] as? [[String: Any]],
                  !results.isEmpty else { continue }
            let items = results.compactMap {
                tmdbPreview($0, type: detail.type)
            }.filter { $0.id != detail.id }
            if !items.isEmpty { return Array(items.prefix(20)) }
        }
        return nil
    }

    /// Fallback: same-genre titles from the user's own catalogs.
    @MainActor
    private static func genreMatched(for detail: MetaDetail,
                                     store: AppStore) async
        -> [MetaPreview] {
        let wanted = Set((detail.genres ?? []).map { $0.lowercased() })
        guard !wanted.isEmpty else { return [] }
        let client = store.addonClient
        var jobs: [(InstalledAddon, AddonCatalog)] = []
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? []
            where catalog.type == detail.type {
                if catalog.extra?.contains(
                    where: { $0.isRequired == true }) == true { continue }
                jobs.append((addon, catalog))
                if jobs.count >= 6 { break }
            }
            if jobs.count >= 6 { break }
        }
        let perCatalog = await withTaskGroup(
            of: [MetaPreview].self
        ) { group in
            for (addon, catalog) in jobs {
                group.addTask {
                    (try? await client.catalog(
                        addon: addon, type: catalog.type,
                        catalogID: catalog.id)) ?? []
                }
            }
            var collected: [[MetaPreview]] = []
            for await items in group { collected.append(items) }
            return collected
        }
        var found: [MetaPreview] = []
        var seen: Set<String> = [detail.id]
        for items in perCatalog {
            for item in items.prefix(100) {
                let genres = Set((item.genres ?? [])
                    .map { $0.lowercased() })
                guard !genres.isDisjoint(with: wanted),
                      seen.insert(item.id).inserted else { continue }
                found.append(item)
                if found.count >= 20 { return found }
            }
        }
        return found
    }

    // MARK: Person works

    @MainActor
    static func personWorks(_ person: PersonRef,
                            store: AppStore) async -> [MetaPreview] {
        if let personID = person.tmdbPersonID,
           let token = tmdbToken(),
           let json = await tmdbGET(
            path: "/person/\(personID)/combined_credits", token: token,
            language: "ar-SA") {
            var seen = Set<String>()
            var works: [(popularity: Double, item: MetaPreview)] = []
            for key in ["cast", "crew"] {
                for entry in (json[key] as? [[String: Any]] ?? [])
                    .prefix(500) {
                    let mediaType = entry["media_type"] as? String
                    let type = mediaType == "tv" ? "series" : "movie"
                    guard let item = tmdbPreview(entry, type: type),
                          seen.insert(item.id).inserted else { continue }
                    let rawPopularity = (entry["popularity"]
                        as? NSNumber)?.doubleValue ?? 0
                    let popularity = rawPopularity.isFinite
                        ? min(max(rawPopularity, 0), 10_000) : 0
                    works.append((popularity, item))
                }
            }
            if !works.isEmpty {
                return store.kidsFiltered(
                    works.sorted { $0.popularity > $1.popularity }
                        .prefix(40).map { $0.item })
            }
        }
        // Fallback: parallel search of the user's add-on catalogs.
        let found = await store.addonClient.search(
            addons: store.enabledAddons, term: person.name)
        return store.kidsFiltered(found)
    }

    // MARK: Arabic subtitle availability

    private struct SubtitleCacheEntry: Codable {
        var available: Bool
        var fetchedAt: Double
    }
    private static let subtitleCacheKey = "wamda.arabicSubtitleCache"

    /// True when an add-on subtitle track is Arabic for one of the
    /// given video ids (title id, first episode id). False/nil both
    /// render as «غير مؤكدة» — other episodes/sources may still have
    /// Arabic, so Wamda never claims definitive absence. Cached 24 h.
    @MainActor
    static func arabicSubtitlesAvailable(store: AppStore, type: String,
                                         videoIDs: [String]) async
        -> Bool {
        // Key carries the enabled add-on set: a cached "no
        // Arabic" from before a subtitle add-on was installed
        // (or enabled) must not stick for 24 h.
        // SHA-256 fingerprint (hash only — manifest URLs
        // carry keys and must not be stored in a cache key).
        // The old djb2 Int hash collided across add-on sets.
        let addonSignature = SHA256.hash(data: Data(
            store.enabledAddons.map(\.manifestURL)
                .joined(separator: ",").utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        let cacheID = "\(type):\(videoIDs.first ?? ""):\(addonSignature)"
        var cache = loadSubtitleCache()
        if let entry = cache[cacheID] {
            let age = Date().timeIntervalSince1970
                - entry.fetchedAt
            // Negative answers expire sooner: add-ons gain
            // Arabic tracks without the add-on set changing.
            let limit: Double = entry.available
                ? 24 * 3600 : 3_600
            if age >= 0, age < limit {
                return entry.available
            }
        }
        let client = store.addonClient
        var available = false
        for videoID in videoIDs where !available {
            let subs = await client.allSubtitles(
                addons: store.enabledAddons, type: type, videoID: videoID)
            available = subs.contains { isArabicLanguage($0.lang) }
        }
        cache[cacheID] = SubtitleCacheEntry(
            available: available,
            fetchedAt: Date().timeIntervalSince1970)
        if cache.count > 300 {
            cache = Dictionary(uniqueKeysWithValues:
                cache.sorted { $0.value.fetchedAt > $1.value.fetchedAt }
                    .prefix(300).map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(cache),
           data.count <= 60_000 {
            UserDefaults.standard.set(data, forKey: subtitleCacheKey)
        }
        return available
    }

    static func isArabicLanguage(_ lang: String) -> Bool {
        let value = lang.lowercased()
        return value == "ar" || value == "ara" || value == "arabic"
            || value.hasPrefix("ar-") || value.hasPrefix("ar_")
            || value.contains("عربي")
    }

    private static func loadSubtitleCache()
        -> [String: SubtitleCacheEntry] {
        guard let data = UserDefaults.standard.data(
                forKey: subtitleCacheKey),
              data.count <= 256_000 else { return [:] }
        if let decoded = try? JSONDecoder().decode(
            [String: SubtitleCacheEntry].self, from: data) {
            return decoded.filter {
                $0.key.count <= 300
                    && $0.value.fetchedAt.isFinite
                    && $0.value.fetchedAt > 0
            }
        }
        // Per-entry tolerant fallback.
        guard let object = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any] else { return [:] }
        var result: [String: SubtitleCacheEntry] = [:]
        for (key, value) in object.prefix(600) {
            guard key.count <= 300,
                  let entryData = try? JSONSerialization.data(
                      withJSONObject: value),
                  let entry = try? JSONDecoder().decode(
                      SubtitleCacheEntry.self, from: entryData),
                  entry.fetchedAt.isFinite, entry.fetchedAt > 0
            else { continue }
            result[key] = entry
        }
        return result
    }

    // MARK: Trailer lookup (Home poster-focus preview)

    @MainActor
    private static var trailerCache:
        [String: (stream: AddonStream?, at: Date)] = [:]

    @MainActor
    static func clearTrailerCache() { trailerCache.removeAll() }

    /// Direct-URL trailer for a catalog item, via add-on meta.
    /// Cached per session (including misses) so focus movement
    /// doesn't refetch. YouTube-only trailers return nil.
    @MainActor
    static func directTrailer(for preview: MetaPreview,
                              store: AppStore) async -> AddonStream? {
        // Add-on set in the key: a miss cached before a
        // trailer-capable add-on was installed must not stick.
        let addonFingerprint = SHA256.hash(data: Data(
            store.enabledAddons.map(\.manifestURL)
                .joined(separator: ",").utf8))
            .prefix(6)
            .map { String(format: "%02x", $0) }.joined()
        let key = "\(preview.type):\(preview.id)"
            + "|\(addonFingerprint)"
        if let cached = trailerCache[key],
           Date().timeIntervalSince(cached.at) < 1_800 {
            return cached.stream
        }
        let client = store.addonClient
        var candidates: [InstalledAddon] = []
        if let source = preview.sourceManifestURL,
           let addon = store.enabledAddons.first(
            where: { $0.manifestURL == source }) {
            candidates.append(addon)
        }
        for addon in store.enabledAddons
        where !candidates.contains(
            where: { $0.manifestURL == addon.manifestURL }) {
            if let resource = addon.manifest.resource(named: "meta"),
               resource.matches(type: preview.type, id: preview.id) {
                candidates.append(addon)
            }
        }
        // Bound the fan-out: 100 installed add-ons must not
        // become 100 parallel meta fetches per poster focus.
        candidates = Array(candidates.prefix(6))
        // Fetch candidate metas in parallel; the earliest
        // candidate (source add-on first) with a playable trailer
        // wins, matching the old sequential preference.
        let results = await withTaskGroup(
            of: (Int, AddonStream?).self
        ) { group in
            for (index, addon) in candidates.enumerated() {
                group.addTask {
                    let detail = try? await client.meta(
                        addon: addon, type: preview.type,
                        id: preview.id)
                    return (index, detail?.trailerStreams?
                        .first { $0.isPlayable })
                }
            }
            var collected: [(Int, AddonStream?)] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.0 < $1.0 }
        }
        let found = results.first { $0.1 != nil }?.1 ?? nil
        if trailerCache.count > 60 {
            // Evict oldest half, not everything.
            let oldest = trailerCache.sorted {
                $0.value.at < $1.value.at
            }.prefix(30).map(\.key)
            for stale in oldest {
                trailerCache.removeValue(forKey: stale)
            }
        }
        trailerCache[key] = (found, Date())
        return found
    }

    // MARK: TMDB plumbing (user token, Keychain only)

    static func tmdbToken() -> String? {
        guard let token = KeychainStore.load(
                KeychainStore.Keys.tmdbToken),
              !token.isEmpty else { return nil }
        return token
    }

    static func resolveTMDBID(metaID: String, type: String,
                                      token: String) async -> Int? {
        if metaID.hasPrefix("tmdb:") {
            let head = metaID.dropFirst(5)
                .split(separator: ":").first
            guard let head, let value = Int(head),
                  (1...999_999_999).contains(value)
            else { return nil }
            return value
        }
        // Strict IMDb id before path interpolation.
        let imdbID = metaID.trimmingCharacters(in: .whitespaces)
            .lowercased()
        let digits = imdbID.dropFirst(2)
        guard imdbID.hasPrefix("tt"),
              (7...10).contains(digits.count),
              digits.allSatisfy({ $0.isNumber }),
              let json = await tmdbGET(
                path: "/find/\(imdbID)?external_source=imdb_id",
                token: token) else { return nil }
        let key = type == "series" ? "tv_results" : "movie_results"
        let first = (json[key] as? [[String: Any]])?.first
        guard let value = (first?["id"] as? NSNumber)?.intValue,
              (1...999_999_999).contains(value) else { return nil }
        return value
    }

    private static func tmdbPreview(_ object: [String: Any],
                                    type: String) -> MetaPreview? {
        guard let tmdbID = (object["id"] as? NSNumber)?.intValue,
              (1...999_999_999).contains(tmdbID),
              let rawName = (object["title"] as? String)
                ?? (object["name"] as? String),
              !rawName.isEmpty else { return nil }
        let name = String(rawName.prefix(300))
        let date = (object["release_date"] as? String)
            ?? (object["first_air_date"] as? String)
        let vote = (object["vote_average"] as? NSNumber)?.doubleValue
        return MetaPreview(
            id: "tmdb:\(tmdbID)", type: type, name: name,
            poster: imageURL(object["poster_path"] as? String,
                             size: "w500"),
            background: imageURL(object["backdrop_path"] as? String,
                                 size: "w780"),
            description: (object["overview"] as? String)
                .map { String($0.prefix(2_000)) },
            releaseInfo: date.flatMap {
                let year = String($0.prefix(4))
                return year.allSatisfy({ $0.isNumber })
                    ? year : nil
            },
            imdbRating: vote.flatMap {
                $0 > 0 && $0 <= 10
                    ? FlexibleDouble(value: $0) : nil
            })
    }

    private static func imageURL(_ path: String?, size: String)
        -> String? {
        // TMDB image paths are "/abc.jpg"; anything else
        // (absolute URL, .., query) is not interpolated.
        guard let path, path.hasPrefix("/"),
              path.count <= 300,
              !path.contains(".."), !path.contains("?"),
              !path.contains("#"),
              path.allSatisfy({
                  $0.isLetter || $0.isNumber
                      || "/._-".contains($0)
              }) else { return nil }
        return "https://image.tmdb.org/t/p/\(size)\(path)"
    }

    private static func profileURL(_ path: String?) -> String? {
        imageURL(path, size: "w185")
    }

    static func tmdbGET(path: String, token: String,
                                language: String? = nil) async
        -> [String: Any]? {
        var path = path
        if let language {
            path += (path.contains("?") ? "&" : "?")
                + "language=\(language)"
        }
        var urlString = "https://api.themoviedb.org/3\(path)"
        var request: URLRequest
        if token.count > 40 {
            guard let url = URL(string: urlString) else { return nil }
            request = URLRequest(url: url)
            request.setValue("Bearer \(token)",
                             forHTTPHeaderField: "Authorization")
        } else {
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            guard let encoded = token.addingPercentEncoding(
                withAllowedCharacters: allowed) else { return nil }
            urlString += (path.contains("?") ? "&" : "?")
                + "api_key=\(encoded)"
            guard let url = URL(string: urlString) else { return nil }
            request = URLRequest(url: url)
        }
        request.timeoutInterval = 15
        // Bounded + ephemeral/no-cache: api_key URLs must not
        // land in a shared URL cache.
        guard let (data, response) = try? await BoundedHTTP.data(
                for: request, limit: 4_000_000),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        return json
    }
}



// MARK: - وش أشوف الليلة؟ (tonight picker)

enum TonightMood: String, CaseIterable, Identifiable {
    case any, action, comedy, drama, thriller, family, horror
    var id: String { rawValue }
    var genreWords: [String] {
        switch self {
        case .any: return []
        case .action: return ["action", "أكشن", "adventure", "مغامرة"]
        case .comedy: return ["comedy", "كوميديا"]
        case .drama: return ["drama", "دراما"]
        case .thriller: return ["thriller", "crime", "إثارة", "جريمة",
                              "mystery", "غموض"]
        case .family: return ["family", "animation", "عائلي", "أنيميشن"]
        case .horror: return ["horror", "رعب"]
        }
    }
}

extension DiscoveryService {
    /// Suggests from قائمتي/library matching available time, mood,
    /// rating. Runtime from item runtime when known; series episodes
    /// count as ~45 min when unknown. Reshuffle = call again with
    /// `excluding` the previous pick.
    @MainActor
    static func tonightPick(store: AppStore, minutes: Int,
                            mood: TonightMood,
                            excluding: String?) -> MetaPreview? {
        let minutes = min(max(minutes, 1), 1_440)
        let candidates = store.myListItems.filter { item in
            item.metaID != excluding
                && !store.isWatched(videoID: item.metaID)
        }
        guard !candidates.isEmpty else { return nil }
        func score(_ item: MediaCollection.Item) -> Double {
            let rating = item.rating.flatMap {
                $0.isFinite ? min(max($0, 0), 10) : nil
            } ?? 6.5
            var value = rating * 10
            let runtime = min(max(
                item.runtimeMinutes
                    ?? (item.type == "series" ? 45 : 110),
                1), 1_440)
            if runtime <= minutes {
                value += 30 - Double(minutes - runtime) * 0.1
            } else {
                value -= Double(runtime - minutes) * 0.8
            }
            if mood != .any {
                let genres = (item.genres ?? []).map { $0.lowercased() }
                if mood.genreWords.contains(where: { word in
                    genres.contains { $0.contains(word) }
                }) {
                    value += 45
                } else if !genres.isEmpty {
                    value -= 25
                }
            }
            // Small randomness so reshuffle feels alive.
            value += Double.random(in: 0...18)
            return value
        }
        guard let best = candidates.max(by: { score($0) < score($1) })
        else { return nil }
        return MetaPreview(
            id: best.metaID, type: best.type, name: best.name,
            poster: best.poster, background: best.background,
            description: best.overview, releaseInfo: best.year.map(String.init),
            imdbRating: best.rating.map(FlexibleDouble.init(value:)),
            genres: best.genres)
    }

    /// Finale badge for an episode, from episode data + show status.
    static func finaleBadge(video: MetaVideo, detail: MetaDetail)
        -> String? {
        guard let videos = detail.videos, !videos.isEmpty,
              let season = video.season,
              let episode = video.episodeNumber else { return nil }
        let seasonEpisodes = videos.filter { $0.season == season }
        let isSeasonLast = seasonEpisodes
            .compactMap(\.episodeNumber).max() == episode
        guard isSeasonLast else { return nil }
        let maxSeason = videos.compactMap(\.season).max() ?? season
        let status = (detail.status ?? "").lowercased()
        let ended = status.contains("ended")
            || status.contains("cancel")
            || status.contains("منتهي")
        if season == maxSeason, ended {
            return "نهاية المسلسل"
        }
        return "آخر حلقة بالموسم"
    }
}

// MARK: - Network speed sampling (honest method)

struct SpeedTestResult {
    var mbps: Double
    var bytesSampled: Int
    var seconds: Double
    var recommendationArabic: String {
        switch mbps {
        case 120...:
            return "ممتاز — ريمكس 4K الثقيل (حتى ~110 Mbps) المفروض يشتغل بسلاسة، خصوصًا بسلك."
        case 70..<120:
            return "قوي — أغلب ريمكس 4K يشتغل؛ الأثقل قد يحتاج بافر أعمق أو سلك."
        case 35..<70:
            return "متوسط — 4K مضغوط و1080p ريمكس مناسب؛ ريمكس 4K الثقيل قد يقطّع."
        case 15..<35:
            return "محدود — 1080p مضغوط مناسب؛ تجنّب الريمكس."
        default:
            return "ضعيف — جرّب 720p أو تحقق من الشبكة/السلك."
        }
    }
}

/// Measures throughput by range-downloading a sample from a stream
/// URL the user already has (no third-party speed-test service, no
/// hardcoded endpoint). Cancels after ~12 MB or ~8 s so it never
/// pulls a whole remux file.
enum NetworkSpeedTester {
    static func measure(url: URL, headers: [String: String])
        async -> SpeedTestResult? {
        guard url.scheme == "https" || url.scheme == "http",
              url.host?.isEmpty == false else { return nil }
        var request = URLRequest(url: url)
        request.setValue("bytes=0-12582911",
                         forHTTPHeaderField: "Range")
        // Only benign playback headers ride along; credential
        // headers from a stream must not leak to whatever
        // host the URL (or a redirect) points at.
        let allowedHeaders: Set<String> = [
            "user-agent", "referer", "origin", "accept",
            "accept-language"
        ]
        for (key, value) in headers
        where allowedHeaders.contains(key.lowercased())
            && value.count <= 1_024 {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.timeoutInterval = 12
        let sampler = SampleDelegate()
        let session = URLSession(
            configuration: .ephemeral, delegate: sampler,
            delegateQueue: nil)
        let start = Date()
        let task = session.dataTask(with: request)
        task.resume()
        // Wait for finish/cancel via the delegate's continuation.
        let bytes = await sampler.waitForCompletion(task: task)
        let seconds = max(Date().timeIntervalSince(start), 0.05)
        session.invalidateAndCancel()
        guard bytes > 200_000 else { return nil }
        return SpeedTestResult(
            mbps: Double(bytes) * 8 / seconds / 1_000_000,
            bytesSampled: bytes, seconds: seconds)
    }

    private final class SampleDelegate: NSObject,
        URLSessionDataDelegate, @unchecked Sendable {
        private var bytes = 0
        private var continuation: CheckedContinuation<Int, Never>?
        private var finished = false
        private let lock = NSLock()

        func waitForCompletion(task: URLSessionDataTask) async -> Int {
            await withCheckedContinuation { continuation in
                lock.lock()
                if finished {
                    let value = bytes
                    lock.unlock()
                    continuation.resume(returning: value)
                } else {
                    self.continuation = continuation
                    lock.unlock()
                    // Hard cap ~8 s.
                    Task {
                        try? await Task.sleep(
                            nanoseconds: 8_000_000_000)
                        task.cancel()
                    }
                }
            }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void) {
            // Never downgrade to http, never carry headers
            // across hosts.
            guard let url = request.url,
                  url.scheme == "https"
                    || (url.scheme == "http"
                        && task.originalRequest?.url?.scheme
                            == "http") else {
                completionHandler(nil)
                return
            }
            var next = request
            if url.host?.lowercased()
                != task.originalRequest?.url?.host?
                    .lowercased() {
                for field in ["Authorization", "Cookie",
                              "Referer", "Origin"] {
                    next.setValue(nil, forHTTPHeaderField: field)
                }
            }
            completionHandler(next)
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            lock.lock()
            bytes += data.count
            let over = bytes >= 12_582_912
            lock.unlock()
            if over { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession,
                        task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            lock.lock()
            finished = true
            let pending = continuation
            continuation = nil
            let value = bytes
            lock.unlock()
            pending?.resume(returning: value)
        }
    }
}

// MARK: - Arabic synopsis (item 36)

extension DiscoveryService {
    /// Arabic synopsis for a title, preferring Arabic per title:
    /// 1. the add-on description when it is already Arabic
    ///    (AIOMetadata configured for Arabic returns this);
    /// 2. TMDB overview with language=ar-SA (user token);
    /// 3. whatever description exists, else nil.
    /// DetailView should display this instead of meta.description
    /// directly.
    @MainActor
    static func arabicSynopsis(for detail: MetaDetail) async
        -> String? {
        if let description = detail.description,
           L10n.containsArabic(description) {
            return description
        }
        if let token = tmdbToken(),
           let tmdbID = await resolveTMDBID(
            metaID: detail.id, type: detail.type, token: token) {
            let kind = detail.type == "series" ? "tv" : "movie"
            if let json = await tmdbGET(
                path: "/\(kind)/\(tmdbID)", token: token,
                language: "ar-SA"),
               let overview = json["overview"] as? String,
               L10n.containsArabic(overview) {
                return overview
            }
        }
        return detail.description
    }
}

// MARK: - Trailer service (item 7)

/// A trailer DetailView can present: a direct stream plays
/// in-app; a YouTube id is shown honestly as YouTube-only (open
/// the YouTube app / search) — Wamda never extracts YouTube
/// streams, which would break YouTube's terms.
struct TrailerInfo: Hashable {
    var directStream: AddonStream?
    var youtubeID: String?
    var name: String?
    var isPlayableInApp: Bool { directStream?.isPlayable == true }
    var youtubeWatchURL: URL? {
        youtubeID.flatMap {
            URL(string: "https://www.youtube.com/watch?v=\($0)")
        }
    }
}

enum TrailerService {
    @MainActor
    private static var cache:
        [String: (info: TrailerInfo?, at: Date)] = [:]

    /// Trailer for a loaded detail page: add-on trailerStreams
    /// first (direct URL, else ytId), then TMDB videos
    /// (language ar-SA, then en-US) with the user's token.
    @MainActor
    static func trailer(for detail: MetaDetail) async
        -> TrailerInfo? {
        let key = "\(detail.type):\(detail.id)"
        if let cached = cache[key],
           Date().timeIntervalSince(cached.at) < 1_800 {
            return cached.info
        }
        var info: TrailerInfo?
        if let direct = detail.trailerStreams?
            .first(where: { $0.isPlayable }) {
            info = TrailerInfo(directStream: direct,
                               name: direct.title ?? direct.name)
        } else if let yt = detail.trailerStreams?
            .first(where: { $0.ytId != nil }) {
            info = TrailerInfo(youtubeID: yt.ytId,
                               name: yt.title ?? yt.name)
        }
        if info == nil {
            info = await tmdbTrailer(metaID: detail.id,
                                     type: detail.type)
        }
        if cache.count > 60 {
            let oldest = cache.sorted {
                $0.value.at < $1.value.at
            }.prefix(30).map(\.key)
            for stale in oldest { cache.removeValue(forKey: stale) }
        }
        cache[key] = (info, Date())
        return info
    }

    /// Trailer for a catalog preview (poster focus / hero):
    /// direct stream via add-on meta, else TMDB YouTube key.
    @MainActor
    static func trailer(for preview: MetaPreview,
                        store: AppStore) async -> TrailerInfo? {
        if let direct = await DiscoveryService.directTrailer(
            for: preview, store: store) {
            return TrailerInfo(directStream: direct,
                               name: direct.title ?? direct.name)
        }
        return await tmdbTrailer(metaID: preview.id,
                                 type: preview.type)
    }

    @MainActor
    static func clearCache() { cache.removeAll() }

    private static func tmdbTrailer(metaID: String, type: String)
        async -> TrailerInfo? {
        guard let token = DiscoveryService.tmdbToken(),
              let tmdbID = await DiscoveryService.resolveTMDBID(
                metaID: metaID, type: type, token: token)
        else { return nil }
        let kind = type == "series" ? "tv" : "movie"
        for language in ["ar-SA", "en-US"] {
            guard let json = await DiscoveryService.tmdbGET(
                path: "/\(kind)/\(tmdbID)/videos", token: token,
                language: language),
                  let results = (json["results"]
                    as? [[String: Any]])?.prefix(100),
                  !results.isEmpty
            else { continue }
            let youtube = results.filter {
                ($0["site"] as? String) == "YouTube"
                    && ($0["key"] as? String) != nil
            }
            // Official Trailer > Trailer > Teaser > anything.
            func rank(_ video: [String: Any]) -> Int {
                let videoType = video["type"] as? String ?? ""
                let official = video["official"] as? Bool ?? false
                switch (videoType, official) {
                case ("Trailer", true): return 0
                case ("Trailer", false): return 1
                case ("Teaser", true): return 2
                case ("Teaser", false): return 3
                default: return 4
                }
            }
            if let best = youtube.min(by: { rank($0) < rank($1) }),
               let key = best["key"] as? String,
               (6...20).contains(key.count),
               key.allSatisfy({
                   $0.isLetter || $0.isNumber
                       || $0 == "-" || $0 == "_"
               }) {
                return TrailerInfo(
                    youtubeID: key,
                    name: (best["name"] as? String)
                        .map { String($0.prefix(200)) })
            }
        }
        return nil
    }
}
