import Foundation

// Models for the generic Stremio add-on protocol.
// Spec: https://stremio.github.io/stremio-addon-sdk/protocol.html
// Decoding is deliberately tolerant: add-ons in the wild vary, unknown
// fields are ignored, and nothing here assumes any particular add-on.

/// A resource an add-on declares, e.g. catalog / meta / stream / subtitles.
/// In the manifest this may be a plain string or an object with types/idPrefixes.
struct AddonResource: Codable, Hashable {
    var name: String
    var types: [String]?
    var idPrefixes: [String]?

    enum CodingKeys: String, CodingKey {
        case name, types, idPrefixes
    }

    init(name: String, types: [String]? = nil,
         idPrefixes: [String]? = nil) {
        self.name = name
        self.types = types
        self.idPrefixes = idPrefixes
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let name = try? single.decode(String.self) {
            self.name = name
            self.types = nil
            self.idPrefixes = nil
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        // Tolerant: some add-ons send a bare string instead of
        // an array; the strict decode dropped the WHOLE
        // resource (lossy array), so its streams/meta vanished.
        types = Self.stringList(c, .types)
        idPrefixes = Self.stringList(c, .idPrefixes)
    }

    private static func stringList(
        _ c: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys) -> [String]? {
        if let list = try? c.decodeIfPresent(
            [String].self, forKey: key) {
            return list
        }
        if let single = try? c.decodeIfPresent(
            String.self, forKey: key), !single.isEmpty {
            return [single]
        }
        return nil
    }

    /// Whether this resource should be queried for the given type/id.
    /// Type spelling varies ("series" vs "tv"/"show", "movie" vs
    /// "film") and prefix case varies, so both compare loosely —
    /// an exact match silently skipped add-ons Stremio queries.
    func matches(type: String, id: String) -> Bool {
        let declaredTypes = (types ?? []).filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if !declaredTypes.isEmpty,
           !declaredTypes.contains(where: {
               Self.typesMatch($0, type)
           }) { return false }
        // An empty prefix matches every id (hasPrefix("") is
        // always true), silently un-restricting the resource.
        let declaredPrefixes = (idPrefixes ?? []).filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if !declaredPrefixes.isEmpty,
           !declaredPrefixes.contains(where: {
               id.lowercased().hasPrefix($0.lowercased())
           }) { return false }
        return true
    }

    /// Canonical stream/meta type: add-ons spell series as
    /// tv/show/tvshow and movie as film; requests and matching
    /// must use one spelling or tt-only stream add-ons that
    /// declare "series" never match a "tv" title (and vice versa).
    static func canonicalType(_ value: String) -> String {
        switch value.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased() {
        case "series", "tv", "show", "tvshow": return "series"
        case "movie", "film": return "movie"
        default:
            return value.trimmingCharacters(
                in: .whitespacesAndNewlines).lowercased()
        }
    }

    static func typesMatch(_ declared: String,
                           _ wanted: String) -> Bool {
        canonicalType(declared) == canonicalType(wanted)
    }
}

struct AddonCatalog: Codable, Hashable, Identifiable {
    var type: String
    var id: String
    var name: String?
    var extra: [Extra]?

    struct Extra: Codable, Hashable {
        var name: String
        var isRequired: Bool?
        var options: [String]?
    }

    var supportsSearch: Bool {
        extra?.contains { $0.name == "search" } ?? false
    }

    /// Declared genre options (search/discover genre filter).
    var genreOptions: [String] {
        extra?.first { $0.name == "genre" }?.options ?? []
    }
}

struct AddonManifest: Codable, Hashable {
    var id: String
    var version: String?
    var name: String
    var description: String?
    var logo: String?
    var types: [String]?
    /// Top-level `idPrefixes`: the default ID prefixes for every
    /// resource that does not declare its own (Stremio manifest
    /// spec). Many add-ons declare prefixes ONLY here and list
    /// resources as plain strings ("stream"), so ignoring this
    /// field queried add-ons for IDs they never claimed — and,
    /// conversely, there was no way to honour their restriction.
    /// The decoder folds these defaults into each resource (see
    /// the tolerant `AddonManifest` decoding below), so every
    /// existing `resource.matches(type:id:)` call site respects
    /// them without change.
    var idPrefixes: [String]? = nil
    var catalogs: [AddonCatalog]?
    var resources: [AddonResource]?
    /// Declared configuration fields (Stremio manifest `config`).
    /// A `language`-keyed entry with options is how some add-ons
    /// declare the language values they accept (item 21).
    var config: [ConfigEntry]?

    struct ConfigEntry: Codable, Hashable {
        var key: String?
        var title: String?
        var type: String?
        var options: [String]?
    }

    func resource(named name: String) -> AddonResource? {
        let wanted = name.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
        return resources?.first {
            $0.name.trimmingCharacters(
                in: .whitespacesAndNewlines).lowercased()
                == wanted
        }
    }

    /// Any resource with this name (case-insensitive) that
    /// matches type/id. Manifests may list e.g. "Stream" plus
    /// a second stream entry with different types/prefixes;
    /// checking only the first silently skipped the match.
    func hasResource(named name: String,
                     matchingType type: String,
                     id: String) -> Bool {
        let wanted = name.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
        return resources?.contains {
            $0.name.trimmingCharacters(
                in: .whitespacesAndNewlines).lowercased()
                == wanted
                && $0.matches(type: type, id: id)
        } ?? false
    }

    /// The language value this add-on declares it accepts for
    /// `preferred` (e.g. "ar"), or nil when it declares no
    /// language surface at all. Sources, in order: the catalog's
    /// `language` extra options, any catalog's language extra,
    /// then a manifest `config` language entry. Option spelling
    /// varies wildly ("ar", "ar-SA", "ara", "Arabic", "العربية"),
    /// so matching is by language family, and the add-on's own
    /// spelling is what gets sent back (item 21).
    func declaredLanguageValue(preferred: String,
                               catalogType: String? = nil,
                               catalogID: String? = nil) -> String? {
        var optionSets: [[String]] = []
        if let catalogType, let catalogID,
           let catalog = catalogs?.first(where: {
               $0.type == catalogType && $0.id == catalogID
           }),
           let extra = catalog.extra?.first(where: {
               $0.name == "language"
           }) {
            optionSets.append(extra.options ?? [])
        }
        for catalog in catalogs ?? [] {
            if let extra = catalog.extra?.first(where: {
                $0.name == "language"
            }) {
                optionSets.append(extra.options ?? [])
            }
        }
        for entry in config ?? []
        where (entry.key ?? "").lowercased() == "language"
            || (entry.title ?? "").lowercased() == "language" {
            optionSets.append(entry.options ?? [])
        }
        guard !optionSets.isEmpty else { return nil }
        for options in optionSets {
            if let match = Self.matchLanguageOption(
                preferred, in: options) {
                return match
            }
        }
        // Declared a language surface but with no usable options
        // list (free-form): the preferred code itself is the
        // protocol value to send.
        if optionSets.contains(where: { $0.isEmpty }) {
            return preferred
        }
        return nil
    }

    /// Whether the manifest declares any language surface
    /// (catalog extra or config entry) at all.
    var declaresLanguage: Bool {
        declaredLanguageValue(preferred: "ar") != nil
            || (catalogs ?? []).contains {
                $0.extra?.contains { $0.name == "language" } ?? false
            }
            || (config ?? []).contains {
                ($0.key ?? "").lowercased() == "language"
            }
    }

    private static func matchLanguageOption(
        _ preferred: String, in options: [String]) -> String? {
        let want = preferred.lowercased()
        let aliases: [String: [String]] = [
            "ar": ["ar", "ara", "arabic", "العربية", "عربي"],
            "en": ["en", "eng", "english"]
        ]
        let wanted = aliases[want] ?? [want]
        for option in options {
            let value = option.trimmingCharacters(
                in: .whitespaces).lowercased()
            if wanted.contains(value) { return option }
            // Regional variants: ar-SA / ar_EG / en-US...
            let base = value.split(
                whereSeparator: { $0 == "-" || $0 == "_" })
                .first.map(String.init) ?? value
            if wanted.contains(base) { return option }
        }
        return nil
    }
}

/// An add-on the user installed by importing its manifest URL.
/// The manifest is cached so the UI works before the first refresh.
struct InstalledAddon: Codable, Identifiable, Hashable {
    var manifestURL: String
    var manifest: AddonManifest
    var isEnabled: Bool = true

    var id: String { manifestURL }

    /// Base URL resources are requested from: manifest URL minus
    /// "/manifest.json". A query string on the manifest URL
    /// (config baked as `manifest.json?key=…`) is NOT part of
    /// the base — appending `/catalog/…` after it built a
    /// broken URL and every resource 404'd. The query rides
    /// separately (`urlQuery`) and AddonClient re-attaches it
    /// at the END of each resource URL.
    var baseURL: String {
        var url = manifestURL.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if let fragmentStart = url.firstIndex(of: "#") {
            url = String(url[..<fragmentStart])
        }
        if let queryStart = url.firstIndex(of: "?") {
            url = String(url[..<queryStart])
        }
        if url.hasSuffix("/manifest.json") {
            url = String(url.dropLast("/manifest.json".count))
        } else if url.hasSuffix("manifest.json") {
            url = String(url.dropLast("manifest.json".count))
        }
        while url.hasSuffix("/") { url.removeLast() }
        return url
    }

    /// Query string carried by the manifest URL, if any
    /// (without the leading "?").
    var urlQuery: String? {
        let trimmed = manifestURL.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard let queryStart = trimmed.firstIndex(of: "?")
        else { return nil }
        var query = String(
            trimmed[trimmed.index(after: queryStart)...])
        if let fragmentStart = query.firstIndex(of: "#") {
            query = String(query[..<fragmentStart])
        }
        return query.isEmpty ? nil : query
    }
}

// MARK: - Meta

/// Validate/normalize an IMDb id: trim, lowercase the tt
/// prefix, digits only after it; an episode-form id
/// (tt…:S:E) reduces to the title id. Anything else is nil
/// rather than a bogus id sent to ratings/stream add-ons.
func normalizedIMDbID(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let head = raw.trimmingCharacters(
        in: .whitespacesAndNewlines)
        .split(separator: ":", omittingEmptySubsequences: false)
        .first.map(String.init) ?? ""
    let lowered = head.lowercased()
    guard lowered.hasPrefix("tt"), lowered.count > 2,
          lowered.dropFirst(2).allSatisfy(\.isNumber)
    else { return nil }
    return lowered
}

struct MetaPreview: Codable, Identifiable, Hashable {
    var id: String
    var type: String
    var name: String
    var poster: String? = nil
    var background: String? = nil
    var logo: String? = nil
    var description: String? = nil
    var releaseInfo: String? = nil
    var year: FlexibleInt? = nil
    var imdbRating: FlexibleDouble? = nil
    var runtime: String? = nil
    var genres: [String]? = nil
    /// Age certification when the add-on provides one (kids filter).
    var certification: String? = nil
    /// IMDb id when the add-on sends it separately (`imdb_id`) —
    /// many catalogs key items by tmdb:/kitsu: id but still carry
    /// the IMDb id here. Ratings (OMDb/RT/Metacritic) need it.
    var imdbID: String? = nil

    /// Which installed add-on produced this item (set client-side, not decoded).
    var sourceManifestURL: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, type, name, poster, background, logo, description
        case releaseInfo, year, imdbRating, runtime, genres, certification
        case imdbID = "imdb_id"
        // Decode-only alternates some add-ons use.
        case overview, synopsis, title
    }

    var resolvedIMDbID: String? {
        normalizedIMDbID(imdbID) ?? normalizedIMDbID(id)
    }

    /// Best-effort anime detection from catalog metadata, used to
    /// keep hero banners to live-action series/movies only.
    var isAnimeLike: Bool {
        let t = type.lowercased()
        if t == "anime" { return true }
        let loweredID = id.lowercased()
        if loweredID.hasPrefix("kitsu:") || loweredID.hasPrefix("mal:")
            || loweredID.hasPrefix("anilist:") { return true }
        let markers = ["animation", "anime", "أنمي", "انمي", "رسوم متحركة"]
        return (genres ?? []).contains { genre in
            let g = genre.lowercased()
            return markers.contains { g.contains($0) }
        }
    }

    var displayYear: String? {
        if let year { return String(year.value) }
        return releaseInfo
    }

    /// Four-digit production year parsed from year/releaseInfo.
    var yearValue: Int? {
        if let year { return year.value }
        guard let releaseInfo else { return nil }
        let digits = releaseInfo.prefix(while: { $0.isNumber })
        return digits.count == 4 ? Int(digits) : nil
    }
}

struct MetaVideo: Codable, Identifiable, Hashable {
    var id: String
    var title: String?
    var name: String?
    var season: Int?
    var episode: Int?
    var number: Int?
    var released: String?
    var overview: String?
    var description: String?
    var thumbnail: String?

    var displayTitle: String { title ?? name ?? id }
    var episodeNumber: Int? { episode ?? number }

    /// The ID stream/subtitle add-ons should be queried with
    /// for this episode. Stream add-ons overwhelmingly key
    /// episodes by IMDb form `tt…:season:episode`; metadata
    /// add-ons (AIOMetadata/TMDB) often key videos by
    /// `tmdb:…:S:E` or similar, which stream add-ons declaring
    /// `idPrefixes: ["tt"]` then never match — the episode
    /// showed no streams even though the same add-ons answer
    /// in Stremio. So: keep an already-IMDb episode ID, else
    /// derive `tt…:S:E` from the title's IMDb ID plus this
    /// video's season/episode (fields first, then a trailing
    /// `:S:E` in the video ID itself), else keep the video ID
    /// unchanged (add-ons declaring that prefix still match).
    /// Local identity (watched/progress) keeps using `id`;
    /// only add-on requests use this.
    func streamRequestID(imdbID: String?) -> String {
        if Self.isIMDbEpisodeID(id) { return id }
        guard let imdbID = normalizedIMDbID(imdbID)
        else { return id }
        let seasonEpisode: (Int, Int)?
        if let season, let episodeNumber {
            seasonEpisode = (season, episodeNumber)
        } else {
            seasonEpisode = Self.trailingSeasonEpisode(in: id)
        }
        guard let (season, episode) = seasonEpisode,
              season >= 0, episode >= 0 else { return id }
        return "\(imdbID):\(season):\(episode)"
    }

    /// `tt1234567:1:2` shape (digits only after the tt prefix).
    static func isIMDbEpisodeID(_ value: String) -> Bool {
        let parts = value.split(separator: ":",
                                omittingEmptySubsequences: false)
        guard parts.count == 3,
              normalizedIMDbID(String(parts[0])) != nil
        else { return false }
        return Int(parts[1]) != nil && Int(parts[2]) != nil
    }

    /// Trailing `:season:episode` of e.g. `tmdb:1399:2:3`.
    /// A single trailing number (`kitsu:123:5`, absolute
    /// numbering) is deliberately not treated as S:E.
    private static func trailingSeasonEpisode(
        in value: String) -> (Int, Int)? {
        let parts = value.split(separator: ":",
                                omittingEmptySubsequences: false)
        // >= 4 parts (prefix:id:S:E): a 3-part id like
        // tmdb:1399:2 is id+one number, not season:episode.
        guard parts.count >= 4,
              let season = Int(parts[parts.count - 2]),
              let episode = Int(parts[parts.count - 1])
        else { return nil }
        return (season, episode)
    }
}

struct MetaDetail: Codable, Hashable {
    var id: String
    var type: String
    var name: String
    var poster: String?
    var background: String?
    var logo: String?
    var description: String?
    var releaseInfo: String?
    var year: FlexibleInt?
    var imdbRating: FlexibleDouble?
    var runtime: String?
    var genres: [String]?
    /// Cast names; some add-ons send objects instead of strings —
    /// FlexibleStringList accepts both (name field).
    var cast: FlexibleStringList?
    var director: FlexibleStringList?
    /// Cast/crew with roles + photos when the add-on sends them
    /// (item 21). Parsed tolerantly from `cast`/`director`
    /// objects, `credits.cast/crew`, and Stremio's
    /// `app_extras.cast/directors` — the old name-only list
    /// silently dropped every photo those payloads carried.
    var castCredits: [MetaCastCredit] = []
    /// Similar/recommended titles when the add-on provides them.
    var recommendations: [MetaPreview]?
    var certification: String?
    /// Show status when provided (Ended/Returning Series/…).
    var status: String?
    var videos: [MetaVideo]?
    var trailerStreams: [AddonStream]?
    /// IMDb id from `imdb_id` when the meta id itself is not tt…
    var imdbID: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, type, name, poster, background, logo, description
        case releaseInfo, year, imdbRating, runtime, genres, cast
        case director, recommendations, certification, status
        case videos, trailerStreams, castCredits
        case imdbID = "imdb_id"
        // Decode-only alternate credit containers.
        case credits
        case actors, directors, links
        case castMembers = "cast_members"
        case appExtras = "app_extras"
        case overview, synopsis, title
    }

    /// Best IMDb id for ratings lookups: explicit field, else a
    /// tt… meta id.
    var resolvedIMDbID: String? {
        normalizedIMDbID(imdbID) ?? normalizedIMDbID(id)
    }

    var asPreview: MetaPreview {
        MetaPreview(
            id: id, type: type, name: name, poster: poster,
            background: background, logo: logo, description: description,
            releaseInfo: releaseInfo, year: year, imdbRating: imdbRating,
            runtime: runtime, genres: genres, certification: certification,
            imdbID: imdbID
        )
    }
}

// MARK: - Streams & subtitles

struct AddonStream: Codable, Identifiable, Hashable {
    var name: String?
    var title: String?
    var description: String?
    var url: String?
    var ytId: String?
    var infoHash: String?
    var fileIdx: Int?
    var behaviorHints: BehaviorHints?

    struct BehaviorHints: Codable, Hashable {
        var bingeGroup: String?
        var notWebReady: Bool?
        var proxyHeaders: ProxyHeaders?

        struct ProxyHeaders: Codable, Hashable {
            var request: [String: String]?
        }
    }

    /// Stable identity for lists; streams have no guaranteed ID
    /// in the protocol. Includes `description` and `fileIdx`:
    /// add-ons routinely return several entries that share
    /// name/title/url (or infoHash) and differ only in the
    /// description (size/codec/cached state) or in which file of
    /// a torrent pack they point at — without those fields
    /// SwiftUI saw duplicate IDs and rows collided/vanished.
    var id: String {
        [name, title, description, url, infoHash, ytId,
         fileIdx.map(String.init)]
            .compactMap { $0 }.joined(separator: "|")
    }

    /// Duplicate-detection key (combined with the add-on's
    /// identity by the caller): the playable target itself.
    /// A direct URL identifies the stream (proxy headers ride
    /// along — the same URL with different required headers is
    /// NOT the same playable stream); otherwise the torrent
    /// infoHash + fileIdx pair does. Entries with neither fall
    /// back to their full identity so distinct unplayable rows
    /// are never merged.
    var dedupKey: String {
        if let url, !url.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty {
            let headers = requestHeaders
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: "&")
            return "url:" + url + "|" + headers
        }
        if let infoHash, !infoHash.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty {
            return "hash:" + infoHash.lowercased()
                + "|file:" + (fileIdx.map(String.init) ?? "-")
        }
        return "id:" + id
    }

    var displayName: String {
        let parts = [name, title].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? "Stream" : parts.joined(separator: " — ")
    }

    /// Only direct-URL streams play as-is. Hash-only streams need
    /// Debrid resolution first (no torrent engine in Wamda).
    var isPlayable: Bool {
        guard let url,
              let parsed = URL(string: url.trimmingCharacters(
                  in: .whitespacesAndNewlines)),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host, !host.isEmpty
        else { return false }
        return true
    }

    /// Torrent stream a configured Debrid provider can turn into a
    /// direct URL (see DebridService / DetailView.playStream).
    var isDebridResolvable: Bool {
        !isPlayable
            && !(infoHash?.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    var requestHeaders: [String: String] {
        behaviorHints?.behaviorProxyHeaders ?? [:]
    }
}

fileprivate extension AddonStream.BehaviorHints {
    var behaviorProxyHeaders: [String: String] { proxyHeaders?.request ?? [:] }
}

struct AddonSubtitle: Codable, Identifiable, Hashable {
    var id: String?
    var url: String
    var lang: String
    /// Add-on that provided this file (filled in by AddonClient;
    /// not part of the wire protocol, absent in older payloads).
    var source: String?

    // The protocol's subtitle objects carry their own `id`; SwiftUI needs one.
    // (Synthesized Codable would clash, so identity is derived below instead.)

    /// File format from the URL extension (srt/ass/vtt…), uppercased.
    var formatLabel: String {
        let ext = URL(string: url)?.pathExtension.lowercased() ?? ""
        return ext.isEmpty ? "—" : ext.uppercased()
    }

    var fileName: String {
        URL(string: url)?.lastPathComponent ?? url
    }

    /// Picker label: language · format · source add-on.
    var pickerLabel: String {
        [lang, formatLabel, source]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// Unique track name handed to the remux engine so the chosen
    /// file can be matched back to its track after load.
    var trackName: String { pickerLabel + " | " + fileName }
}

// MARK: - Response envelopes

// Missing/null result keys decode as empty (never throw): an
// add-on answering `{}` or `{"metas": null}` for an empty
// catalog used to surface as a hard "bad response" error.
// `results`/`items` alternates cover non-spec add-ons.
struct CatalogResponse: Decodable {
    var metas: [MetaPreview]
    private enum CodingKeys: String, CodingKey {
        case metas, results, items
    }
    init(from decoder: Decoder) throws {
        if let list = try? LossyArray<MetaPreview>(from: decoder) {
            metas = list.elements
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        metas = c.tolerantLossy([MetaPreview].self, forKey: .metas)
        if metas.isEmpty {
            metas = c.tolerantLossy([MetaPreview].self,
                                    forKey: .results)
        }
        if metas.isEmpty {
            metas = c.tolerantLossy([MetaPreview].self,
                                    forKey: .items)
        }
    }
}

struct MetaResponse: Decodable {
    var meta: MetaDetail
    private enum CodingKeys: String, CodingKey { case meta, result }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Missing/null meta -> empty detail; AddonClient treats
        // id-less+name-less as no answer instead of an error.
        meta = c.tolerantOptional(MetaDetail.self, forKey: .meta)
            ?? c.tolerantOptional(MetaDetail.self, forKey: .result)
            ?? MetaDetail(id: "", type: "movie", name: "")
    }
}

struct StreamResponse: Decodable {
    var streams: [AddonStream]
    private enum CodingKeys: String, CodingKey { case streams, results }
    init(from decoder: Decoder) throws {
        if let list = try? LossyArray<AddonStream>(from: decoder) {
            streams = list.elements
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        streams = c.tolerantLossy([AddonStream].self, forKey: .streams)
        if streams.isEmpty {
            streams = c.tolerantLossy([AddonStream].self,
                                      forKey: .results)
        }
    }
}

struct SubtitlesResponse: Decodable {
    var subtitles: [AddonSubtitle]
    private enum CodingKeys: String, CodingKey {
        case subtitles, results
    }
    init(from decoder: Decoder) throws {
        if let list = try? LossyArray<AddonSubtitle>(from: decoder) {
            subtitles = list.elements
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subtitles = c.tolerantLossy([AddonSubtitle].self,
                                    forKey: .subtitles)
        if subtitles.isEmpty {
            subtitles = c.tolerantLossy([AddonSubtitle].self,
                                        forKey: .results)
        }
    }
}

/// A list that decodes from ["Name", …] or [{"name": "Name"}, …].
struct FlexibleStringList: Codable, Hashable {
    var values: [String]

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let single = try? c.decode(String.self) {
            values = single.isEmpty ? [] : [single]
            return
        }
        // Element-wise: one numeric/object element must not
        // drop the whole list (genres/options/cast). Each
        // element decodes exactly once into Element, whose
        // init never throws, so the container always advances
        // by one (a failed speculative decode might not).
        if let list = try? LossyArray<Element>(from: decoder) {
            values = Array(list.elements.compactMap(\.text)
                .prefix(500))
            return
        }
        values = []
    }

    private struct Element: Decodable {
        var text: String?
        private enum CodingKeys: String, CodingKey { case name }
        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer() {
                if let value = try? single.decode(String.self) {
                    text = value.isEmpty ? nil : value
                    return
                }
                if let number = try? single.decode(Double.self),
                   number.isFinite {
                    text = number == number.rounded()
                        && abs(number) < 9.0e15
                        ? String(Int(number)) : String(number)
                    return
                }
            }
            if let keyed = try? decoder.container(
                    keyedBy: CodingKeys.self),
               let name = keyed.tolerantOptional(
                    String.self, forKey: .name),
               !name.isEmpty {
                text = name
                return
            }
            text = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(values)
    }
}

/// One cast/crew member as parsed from add-on meta, with the
/// photo/role fields add-ons actually send (item 21).
struct MetaCastCredit: Codable, Hashable, Identifiable {
    var name: String
    var role: String?
    var photoURL: String?
    var isDirector: Bool = false
    var id: String { name + "|" + (role ?? "") }

    /// Tolerant credit-object shape: every spelling seen in the
    /// wild for name / character / photo.
    private struct RawCredit: Decodable {
        var name: String?
        var character: String?
        var characterName: String?
        var role: String?
        var job: String?
        var photo: String?
        var profilePath: String?
        var profile: String?
        var profileURL: String?
        var image: String?
        var imageURL: String?
        var picture: String?
        var img: String?
        var thumbnail: String?
        var headshot: String?
        var avatar: String?
        var avatarURL: String?
        var poster: String?
        var photoURL: String?
        /// Some add-ons nest the person: {"person": {"name": …,
        /// "profile_path": …}, "character": …}.
        var person: RawPerson?

        struct RawPerson: Decodable {
            var name: String?
            var profilePath: String?
            var profile: String?
            var image: String?
            var photo: String?
            enum CodingKeys: String, CodingKey {
                case name, profile, image, photo
                case profilePath = "profile_path"
            }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(
                    keyedBy: CodingKeys.self)
                name = c.tolerantOptional(String.self, forKey: .name)
                profilePath = c.tolerantOptional(
                    String.self, forKey: .profilePath)
                profile = c.tolerantOptional(String.self,
                                             forKey: .profile)
                image = c.tolerantOptional(String.self, forKey: .image)
                photo = c.tolerantOptional(String.self, forKey: .photo)
            }
        }

        enum CodingKeys: String, CodingKey {
            case name, character, role, job, photo, image, avatar
            case poster, profile, picture, img, thumbnail, headshot
            case person
            case characterName = "character_name"
            case profilePath = "profile_path"
            case profileURL = "profile_url"
            case imageURL = "image_url"
            case avatarURL = "avatar_url"
            case photoURL = "photo_url"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.tolerantOptional(String.self, forKey: .name)
            character = c.tolerantOptional(String.self,
                                           forKey: .character)
            characterName = c.tolerantOptional(
                String.self, forKey: .characterName)
            role = c.tolerantOptional(String.self, forKey: .role)
            job = c.tolerantOptional(String.self, forKey: .job)
            photo = c.tolerantOptional(String.self, forKey: .photo)
            profilePath = c.tolerantOptional(String.self,
                                             forKey: .profilePath)
            profile = c.tolerantOptional(String.self,
                                         forKey: .profile)
            profileURL = c.tolerantOptional(String.self,
                                            forKey: .profileURL)
            image = c.tolerantOptional(String.self, forKey: .image)
            imageURL = c.tolerantOptional(String.self,
                                          forKey: .imageURL)
            picture = c.tolerantOptional(String.self,
                                         forKey: .picture)
            img = c.tolerantOptional(String.self, forKey: .img)
            thumbnail = c.tolerantOptional(String.self,
                                           forKey: .thumbnail)
            headshot = c.tolerantOptional(String.self,
                                          forKey: .headshot)
            avatar = c.tolerantOptional(String.self, forKey: .avatar)
            avatarURL = c.tolerantOptional(String.self,
                                           forKey: .avatarURL)
            poster = c.tolerantOptional(String.self, forKey: .poster)
            photoURL = c.tolerantOptional(String.self,
                                          forKey: .photoURL)
            person = c.tolerantOptional(RawPerson.self,
                                        forKey: .person)
        }

        var resolvedName: String? { name ?? person?.name }
        var resolvedRole: String? {
            character ?? characterName ?? role ?? job
        }
        var resolvedPhoto: String? {
            let candidates: [String?] = [
                photo, photoURL, profilePath, profile,
                profileURL, person?.profilePath,
                person?.photo, person?.profile,
                person?.image, image, imageURL,
                picture, img, thumbnail, headshot,
                avatar, avatarURL, poster
            ]
            let first = candidates.compactMap { $0 }.first
            return MetaCastCredit.normalizedPhotoURL(first)
        }
    }

    /// Stremio `links` entries (Cinemeta): cast/directors are
    /// name-only links with a category, no photo field at all.
    private struct RawLink: Decodable {
        var name: String?
        var category: String?
        private enum CodingKeys: String, CodingKey {
            case name, category
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.tolerantOptional(String.self, forKey: .name)
            category = c.tolerantOptional(String.self,
                                          forKey: .category)
        }
    }

    // Lossy per list: one bad list (or element) must not drop
    // the whole credits container and every photo with it.
    private struct RawCredits: Decodable {
        var cast: [RawCredit]?
        var crew: [RawCredit]?
        var actors: [RawCredit]?
        var directors: [RawCredit]?
        private enum CodingKeys: String, CodingKey {
            case cast, crew, actors, directors
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            cast = c.contains(.cast)
                ? c.tolerantLossy([RawCredit].self, forKey: .cast)
                : nil
            crew = c.contains(.crew)
                ? c.tolerantLossy([RawCredit].self, forKey: .crew)
                : nil
            actors = c.contains(.actors)
                ? c.tolerantLossy([RawCredit].self, forKey: .actors)
                : nil
            directors = c.contains(.directors)
                ? c.tolerantLossy([RawCredit].self,
                                  forKey: .directors) : nil
        }
    }

    private struct RawAppExtras: Decodable {
        var cast: [RawCredit]?
        var actors: [RawCredit]?
        var directors: [RawCredit]?
        var director: [RawCredit]?
        private enum CodingKeys: String, CodingKey {
            case cast, actors, directors, director
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            cast = c.contains(.cast)
                ? c.tolerantLossy([RawCredit].self, forKey: .cast)
                : nil
            actors = c.contains(.actors)
                ? c.tolerantLossy([RawCredit].self, forKey: .actors)
                : nil
            directors = c.contains(.directors)
                ? c.tolerantLossy([RawCredit].self,
                                  forKey: .directors) : nil
            director = c.contains(.director)
                ? c.tolerantLossy([RawCredit].self,
                                  forKey: .director) : nil
        }
    }

    /// Merge every credit container in a meta payload, richest
    /// first (photo-bearing entries win per name), then fall
    /// back to the plain name lists so nothing regresses.
    static func parse(
        from c: KeyedDecodingContainer<MetaDetail.CodingKeys>,
        castNames: [String],
        directorNames: [String]
    ) -> [MetaCastCredit] {
        var ordered: [MetaCastCredit] = []
        func add(_ raw: RawCredit, isDirector: Bool) {
            guard let name = raw.resolvedName?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { return }
            let credit = MetaCastCredit(
                name: name,
                role: raw.resolvedRole
                    ?? (isDirector ? "إخراج" : nil),
                photoURL: raw.resolvedPhoto,
                isDirector: isDirector)
            if let index = ordered.firstIndex(where: {
                $0.name.lowercased() == name.lowercased()
                    && $0.isDirector == isDirector
            }) {
                // Keep the richer entry (photo/role) per person.
                if ordered[index].photoURL == nil {
                    ordered[index].photoURL = credit.photoURL
                }
                if ordered[index].role == nil {
                    ordered[index].role = credit.role
                }
            } else {
                ordered.append(credit)
            }
        }
        // Our own persisted form first (round-trip). Every
        // source is capped: the membership scans below are
        // O(n^2), so an unbounded credit list (thousands of
        // crew rows) froze meta decoding.
        for credit in c.tolerantLossy([MetaCastCredit].self,
                                      forKey: .castCredits)
            .prefix(300) {
            if !ordered.contains(where: {
                $0.name == credit.name
                    && $0.isDirector == credit.isDirector
            }) {
                ordered.append(credit)
            }
        }
        if let extras = c.tolerantOptional(RawAppExtras.self,
                                           forKey: .appExtras) {
            for raw in (extras.directors ?? extras.director ?? []).prefix(100) {
                add(raw, isDirector: true)
            }
            for raw in (extras.cast ?? extras.actors ?? []).prefix(300) {
                add(raw, isDirector: false)
            }
        }
        if let credits = c.tolerantOptional(RawCredits.self,
                                            forKey: .credits) {
            for raw in (credits.crew ?? []).prefix(300)
            where (raw.job ?? "").lowercased() == "director" {
                add(raw, isDirector: true)
            }
            for raw in (credits.directors ?? []).prefix(100) {
                add(raw, isDirector: true)
            }
            for raw in (credits.cast ?? credits.actors ?? []).prefix(300) {
                add(raw, isDirector: false)
            }
        }
        for raw in c.tolerantLossy([RawCredit].self,
                                   forKey: .directors).prefix(100) {
            add(raw, isDirector: true)
        }
        for raw in c.tolerantLossy([RawCredit].self,
                                   forKey: .actors).prefix(300) {
            add(raw, isDirector: false)
        }
        for raw in c.tolerantLossy([RawCredit].self,
                                   forKey: .castMembers).prefix(300) {
            add(raw, isDirector: false)
        }
        // Cinemeta-style links: names only, last resort before
        // the plain name lists (TMDB fills photos later).
        for link in c.tolerantLossy([RawLink].self, forKey: .links)
            .prefix(300) {
            let category = (link.category ?? "").lowercased()
            let isDirector = category.contains("director")
            guard isDirector || category.contains("actor")
                    || category.contains("cast"),
                  let name = link.name?.trimmingCharacters(
                    in: .whitespacesAndNewlines),
                  !name.isEmpty,
                  !ordered.contains(where: {
                      $0.name.lowercased() == name.lowercased()
                          && $0.isDirector == isDirector
                  }) else { continue }
            let credit = MetaCastCredit(
                name: name,
                role: isDirector ? "إخراج" : nil,
                photoURL: nil, isDirector: isDirector)
            if isDirector {
                ordered.insert(credit, at: min(
                    ordered.filter(\.isDirector).count,
                    ordered.count))
            } else {
                ordered.append(credit)
            }
        }
        for raw in c.tolerantLossy([RawCredit].self, forKey: .cast)
            .prefix(300) {
            add(raw, isDirector: false)
        }
        for raw in c.tolerantLossy([RawCredit].self,
                                   forKey: .director).prefix(100) {
            add(raw, isDirector: true)
        }
        for name in directorNames.prefix(100)
        where !ordered.contains(where: {
            $0.name == name && $0.isDirector
        }) {
            ordered.insert(
                MetaCastCredit(name: name, role: "إخراج",
                               photoURL: nil, isDirector: true),
                at: min(ordered.filter(\.isDirector).count,
                        ordered.count))
        }
        for name in castNames.prefix(300)
        where !ordered.contains(where: { $0.name == name }) {
            ordered.append(MetaCastCredit(
                name: name, role: nil, photoURL: nil,
                isDirector: false))
        }
        return Array(ordered.prefix(300))
    }

    /// Absolute photo URL from the shapes add-ons send: full
    /// URL, protocol-relative, or a TMDB profile path.
    static func normalizedPhotoURL(_ raw: String?) -> String? {
        guard let raw = raw?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        let lowered = raw.lowercased()
        if lowered.hasPrefix("http://")
            || lowered.hasPrefix("https://") {
            // Host required; a bare scheme is not a photo.
            guard let parsed = URL(string: raw),
                  let host = parsed.host, !host.isEmpty
            else { return nil }
            return raw
        }
        // Any other explicit scheme (data:, file:, blob:…)
        // is not fetchable artwork — never hand it to the
        // image loader.
        if lowered.contains("://")
            || lowered.hasPrefix("data:")
            || lowered.hasPrefix("file:")
            || lowered.hasPrefix("blob:") {
            return nil
        }
        if raw.hasPrefix("//") { return "https:" + raw }
        if raw.hasPrefix("/") {
            return "https://image.tmdb.org/t/p/w185" + raw
        }
        // Bare host/path or bare TMDB filename ("/abc.jpg" with
        // the slash stripped by some add-ons).
        if raw.contains("/") {
            return "https://" + raw
        }
        if raw.contains(".") {
            return "https://image.tmdb.org/t/p/w185/" + raw
        }
        return nil
    }
}

/// One cast/crew member for the detail-page طاقم العمل row.
/// Photos/roles come from TMDB credits when a token is available;
/// add-on meta usually carries names only (honest placeholder then).
struct PersonCredit: Identifiable, Hashable {
    var name: String
    var role: String?
    var photoURL: String?
    var tmdbPersonID: Int?
    var isDirector: Bool = false
    var id: String { name + "|" + (role ?? "") }
}

extension PersonCredit {
    init(_ credit: MetaCastCredit) {
        self.init(name: credit.name, role: credit.role,
                  photoURL: credit.photoURL, tmdbPersonID: nil,
                  isDirector: credit.isDirector)
    }
}

/// Navigation target for a person's works page.
struct PersonRef: Identifiable, Hashable {
    var name: String
    var tmdbPersonID: Int?
    var photoURL: String?
    var id: String { name + "|\(tmdbPersonID ?? 0)" }
}

// MARK: - Flexible numbers (add-ons send "8.7" and 8.7 interchangeably)

struct FlexibleDouble: Codable, Hashable {
    var value: Double
    init(value: Double) { self.value = value }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let d = try? c.decode(Double.self), d.isFinite {
            value = d
        } else if let s = try? c.decode(String.self),
                  let d = Self.parse(s) {
            value = d
        } else {
            throw DecodingError.dataCorruptedError(
                in: c, debugDescription: "Expected number or numeric string")
        }
    }

    /// "8.7", "8,7", "8.7/10", " 8.7 " -> 8.7. Leading
    /// numeric run only; a string with no leading number
    /// stays undecodable so the field drops, not invents 0.
    static func parse(_ raw: String) -> Double? {
        let text = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        var run = ""
        for character in text {
            if character.isNumber
                || (character == "." && !run.contains("."))
                || (run.isEmpty && character == "-") {
                run.append(character)
            } else { break }
        }
        guard let value = Double(run), value.isFinite
        else { return nil }
        return value
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(value)
    }
}

struct FlexibleInt: Codable, Hashable {
    var value: Int
    init(value: Int) { self.value = value }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) {
            value = i
        } else if let d = try? c.decode(Double.self),
                  d.isFinite, abs(d) < 9.0e15 {
            // 2020.0 (JSON has one number type; some encoders
            // emit years/fileIdx as floats).
            value = Int(d.rounded())
        } else if let s = try? c.decode(String.self),
                  let d = FlexibleDouble.parse(s),
                  abs(d) < 9.0e15 {
            value = Int(d.rounded())
        } else {
            throw DecodingError.dataCorruptedError(
                in: c, debugDescription: "Expected integer or numeric string")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(value)
    }
}

// MARK: - Tolerant Codable (item 16/18)
//
// Installed add-ons persist their cached manifest. Synthesized
// decoding required every non-optional key, so a manifest cached by
// an older build (missing a field added later, e.g. isEnabled)
// failed the whole add-ons array and every add-on "disappeared"
// after an update. These default every missing/bad field; they live
// in extensions so memberwise initializers stay available.

extension AddonCatalog {
    private enum CodingKeys: String, CodingKey {
        case type, id, name, extra
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = c.tolerant(String.self, forKey: .type, default: "movie")
        id = c.tolerant(String.self, forKey: .id, default: "")
        name = c.tolerantOptional(String.self, forKey: .name)
        extra = c.contains(.extra)
            ? c.tolerantLossy([Extra].self, forKey: .extra) : nil
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(extra, forKey: .extra)
    }
}

extension AddonCatalog.Extra {
    private enum CodingKeys: String, CodingKey {
        case name, isRequired, options
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = c.tolerant(String.self, forKey: .name, default: "")
        isRequired = c.tolerantOptional(Bool.self, forKey: .isRequired)
        options = c.tolerantOptional(FlexibleStringList.self,
                                     forKey: .options)?.values
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(isRequired, forKey: .isRequired)
        try c.encodeIfPresent(options, forKey: .options)
    }
}

extension AddonManifest {
    private enum CodingKeys: String, CodingKey {
        case id, version, name, description, logo, types, idPrefixes
        case catalogs, resources, config
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.tolerant(String.self, forKey: .id, default: "")
        version = c.tolerantOptional(String.self, forKey: .version)
        name = c.tolerant(String.self, forKey: .name, default: "Add-on")
        description = c.tolerantOptional(String.self,
                                         forKey: .description)
        logo = c.tolerantOptional(String.self, forKey: .logo)
        types = c.tolerantOptional([String].self, forKey: .types)
        idPrefixes = c.tolerantOptional([String].self,
                                        forKey: .idPrefixes)
        catalogs = c.contains(.catalogs)
            ? c.tolerantLossy([AddonCatalog].self, forKey: .catalogs)
            : nil
        let decodedResources = c.contains(.resources)
            ? c.tolerantLossy([AddonResource].self, forKey: .resources)
            : nil
        // Manifest-level `types`/`idPrefixes` are the defaults
        // for resources that don't declare their own (plain
        // string resources never do). Fold them in here so
        // `resource.matches(type:id:)` — the check every call
        // site already makes — honours the top level too. A
        // resource's own declaration (even an empty array,
        // which `matches` treats as unrestricted) always wins.
        if let decodedResources, !decodedResources.isEmpty {
            resources = decodedResources.map { resource in
                var resource = resource
                if resource.types == nil { resource.types = types }
                if resource.idPrefixes == nil {
                    resource.idPrefixes = idPrefixes
                }
                return resource
            }
        } else if catalogs?.isEmpty == false || types?.isEmpty == false {
            // Manifest omits `resources` entirely (seen in the
            // wild): infer the standard set from what it does
            // declare, or meta/stream/subtitles were never
            // queried at all. A resource the add-on does not
            // actually serve just fails its request, which
            // every aggregation already swallows per add-on.
            var inferred = ["meta", "stream", "subtitles"]
            if catalogs?.isEmpty == false {
                inferred.insert("catalog", at: 0)
            }
            resources = inferred.map {
                AddonResource(name: $0, types: types,
                              idPrefixes: idPrefixes)
            }
        } else {
            resources = decodedResources
        }
        config = c.contains(.config)
            ? c.tolerantLossy([ConfigEntry].self, forKey: .config)
            : nil
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(version, forKey: .version)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(logo, forKey: .logo)
        try c.encodeIfPresent(types, forKey: .types)
        try c.encodeIfPresent(idPrefixes, forKey: .idPrefixes)
        try c.encodeIfPresent(catalogs, forKey: .catalogs)
        try c.encodeIfPresent(resources, forKey: .resources)
        try c.encodeIfPresent(config, forKey: .config)
    }
}

extension AddonManifest.ConfigEntry {
    private enum CodingKeys: String, CodingKey {
        case key, title, type, options
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = c.tolerantOptional(String.self, forKey: .key)
        title = c.tolerantOptional(String.self, forKey: .title)
        type = c.tolerantOptional(String.self, forKey: .type)
        options = c.tolerantOptional(FlexibleStringList.self,
                                     forKey: .options)?.values
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(key, forKey: .key)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(options, forKey: .options)
    }
}

extension InstalledAddon {
    private enum CodingKeys: String, CodingKey {
        case manifestURL, manifest, isEnabled
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        manifestURL = c.tolerant(String.self, forKey: .manifestURL,
                                 default: "")
        manifest = c.tolerant(
            AddonManifest.self, forKey: .manifest,
            default: AddonManifest(id: "", name: "Add-on"))
        isEnabled = c.tolerant(Bool.self, forKey: .isEnabled,
                               default: true)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(manifestURL, forKey: .manifestURL)
        try c.encode(manifest, forKey: .manifest)
        try c.encode(isEnabled, forKey: .isEnabled)
    }
}

extension MetaPreview {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.tolerant(String.self, forKey: .id, default: "")
        type = c.tolerant(String.self, forKey: .type, default: "movie")
        name = c.tolerantOptional(String.self, forKey: .name)
            ?? c.tolerant(String.self, forKey: .title, default: "")
        poster = c.tolerantOptional(String.self, forKey: .poster)
        background = c.tolerantOptional(String.self, forKey: .background)
        logo = c.tolerantOptional(String.self, forKey: .logo)
        description = c.tolerantOptional(String.self,
                                         forKey: .description)
            ?? c.tolerantOptional(String.self, forKey: .overview)
            ?? c.tolerantOptional(String.self, forKey: .synopsis)
        releaseInfo = c.tolerantOptional(String.self,
                                         forKey: .releaseInfo)
        year = c.tolerantOptional(FlexibleInt.self, forKey: .year)
        imdbRating = c.tolerantOptional(FlexibleDouble.self,
                                        forKey: .imdbRating)
        runtime = c.tolerantOptional(String.self, forKey: .runtime)
        genres = c.tolerantOptional([String].self, forKey: .genres)
            ?? c.tolerantOptional(FlexibleStringList.self,
                                  forKey: .genres)?.values
        certification = c.tolerantOptional(String.self,
                                           forKey: .certification)
        imdbID = c.tolerantOptional(String.self, forKey: .imdbID)
            ?? c.tolerantOptional(String.self, forKey: .id)
                .flatMap { $0.hasPrefix("tt") ? $0 : nil }
        sourceManifestURL = nil
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(type, forKey: .type)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encodeIfPresent(background, forKey: .background)
        try c.encodeIfPresent(logo, forKey: .logo)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(releaseInfo, forKey: .releaseInfo)
        try c.encodeIfPresent(year, forKey: .year)
        try c.encodeIfPresent(imdbRating, forKey: .imdbRating)
        try c.encodeIfPresent(runtime, forKey: .runtime)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(certification, forKey: .certification)
        try c.encodeIfPresent(imdbID, forKey: .imdbID)
    }
}

extension MetaDetail {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.tolerant(String.self, forKey: .id, default: "")
        type = c.tolerant(String.self, forKey: .type, default: "movie")
        name = c.tolerantOptional(String.self, forKey: .name)
            ?? c.tolerant(String.self, forKey: .title, default: "")
        poster = c.tolerantOptional(String.self, forKey: .poster)
        background = c.tolerantOptional(String.self, forKey: .background)
        logo = c.tolerantOptional(String.self, forKey: .logo)
        description = c.tolerantOptional(String.self,
                                         forKey: .description)
            ?? c.tolerantOptional(String.self, forKey: .overview)
            ?? c.tolerantOptional(String.self, forKey: .synopsis)
        releaseInfo = c.tolerantOptional(String.self,
                                         forKey: .releaseInfo)
        year = c.tolerantOptional(FlexibleInt.self, forKey: .year)
        imdbRating = c.tolerantOptional(FlexibleDouble.self,
                                        forKey: .imdbRating)
        runtime = c.tolerantOptional(String.self, forKey: .runtime)
        genres = c.tolerantOptional([String].self, forKey: .genres)
            ?? c.tolerantOptional(FlexibleStringList.self,
                                  forKey: .genres)?.values
        cast = c.tolerantOptional(FlexibleStringList.self, forKey: .cast)
        director = c.tolerantOptional(FlexibleStringList.self,
                                      forKey: .director)
        recommendations = c.contains(.recommendations)
            ? c.tolerantLossy([MetaPreview].self,
                              forKey: .recommendations) : nil
        certification = c.tolerantOptional(String.self,
                                           forKey: .certification)
        status = c.tolerantOptional(String.self, forKey: .status)
        videos = c.contains(.videos)
            ? c.tolerantLossy([MetaVideo].self, forKey: .videos) : nil
        trailerStreams = c.contains(.trailerStreams)
            ? c.tolerantLossy([AddonStream].self,
                              forKey: .trailerStreams) : nil
        imdbID = c.tolerantOptional(String.self, forKey: .imdbID)
        castCredits = MetaCastCredit.parse(from: c,
                                           castNames: cast?.values ?? [],
                                           directorNames:
                                               director?.values ?? [])
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(type, forKey: .type)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encodeIfPresent(background, forKey: .background)
        try c.encodeIfPresent(logo, forKey: .logo)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(releaseInfo, forKey: .releaseInfo)
        try c.encodeIfPresent(year, forKey: .year)
        try c.encodeIfPresent(imdbRating, forKey: .imdbRating)
        try c.encodeIfPresent(runtime, forKey: .runtime)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(cast, forKey: .cast)
        try c.encodeIfPresent(director, forKey: .director)
        if !castCredits.isEmpty {
            try c.encode(castCredits, forKey: .castCredits)
        }
        try c.encodeIfPresent(recommendations, forKey: .recommendations)
        try c.encodeIfPresent(certification, forKey: .certification)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(videos, forKey: .videos)
        try c.encodeIfPresent(trailerStreams, forKey: .trailerStreams)
        try c.encodeIfPresent(imdbID, forKey: .imdbID)
    }
}

extension MetaVideo {
    private enum CodingKeys: String, CodingKey {
        case id, title, name, season, episode, number, released
        case overview, description, thumbnail, synopsis, plot
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.tolerant(String.self, forKey: .id, default: "")
        title = c.tolerantOptional(String.self, forKey: .title)
        name = c.tolerantOptional(String.self, forKey: .name)
        season = c.tolerantOptional(Int.self, forKey: .season)
        episode = c.tolerantOptional(Int.self, forKey: .episode)
        number = c.tolerantOptional(Int.self, forKey: .number)
        released = c.tolerantOptional(String.self, forKey: .released)
        overview = c.tolerantOptional(String.self, forKey: .overview)
            ?? c.tolerantOptional(String.self, forKey: .synopsis)
            ?? c.tolerantOptional(String.self, forKey: .plot)
        description = c.tolerantOptional(String.self,
                                         forKey: .description)
        thumbnail = c.tolerantOptional(String.self, forKey: .thumbnail)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(season, forKey: .season)
        try c.encodeIfPresent(episode, forKey: .episode)
        try c.encodeIfPresent(number, forKey: .number)
        try c.encodeIfPresent(released, forKey: .released)
        try c.encodeIfPresent(overview, forKey: .overview)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(thumbnail, forKey: .thumbnail)
    }
}

extension AddonSubtitle {
    private enum CodingKeys: String, CodingKey {
        case id, url, lang, source
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.tolerantOptional(String.self, forKey: .id)
        url = c.tolerant(String.self, forKey: .url, default: "")
        lang = c.tolerant(String.self, forKey: .lang, default: "")
        source = c.tolerantOptional(String.self, forKey: .source)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(id, forKey: .id)
        try c.encode(url, forKey: .url)
        try c.encode(lang, forKey: .lang)
        try c.encodeIfPresent(source, forKey: .source)
    }
}

// MARK: - Tolerant stream / credit decoding
//
// Synthesized decoding dropped a whole stream when one field
// drifted type — `fileIdx: "0"`, `notWebReady: "true"`, a
// numeric header value, a numeric name. These decode every
// field tolerantly (see KeyedDecodingContainer helpers in
// Settings.swift) so only the bad field is lost.

extension AddonStream {
    private enum CodingKeys: String, CodingKey {
        case name, title, description, url, ytId, infoHash
        case fileIdx, behaviorHints
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = c.tolerantOptional(String.self, forKey: .name)
        title = c.tolerantOptional(String.self, forKey: .title)
        description = c.tolerantOptional(String.self,
                                         forKey: .description)
        url = c.tolerantOptional(String.self, forKey: .url)
        ytId = c.tolerantOptional(String.self, forKey: .ytId)
        infoHash = c.tolerantOptional(String.self, forKey: .infoHash)
        fileIdx = c.tolerantOptional(Int.self, forKey: .fileIdx)
        behaviorHints = c.tolerantOptional(BehaviorHints.self,
                                           forKey: .behaviorHints)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(url, forKey: .url)
        try c.encodeIfPresent(ytId, forKey: .ytId)
        try c.encodeIfPresent(infoHash, forKey: .infoHash)
        try c.encodeIfPresent(fileIdx, forKey: .fileIdx)
        try c.encodeIfPresent(behaviorHints, forKey: .behaviorHints)
    }
}

extension AddonStream.BehaviorHints {
    private enum CodingKeys: String, CodingKey {
        case bingeGroup, notWebReady, proxyHeaders
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bingeGroup = c.tolerantOptional(String.self,
                                        forKey: .bingeGroup)
        notWebReady = c.tolerantOptional(Bool.self,
                                         forKey: .notWebReady)
        proxyHeaders = c.tolerantOptional(ProxyHeaders.self,
                                          forKey: .proxyHeaders)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(bingeGroup, forKey: .bingeGroup)
        try c.encodeIfPresent(notWebReady, forKey: .notWebReady)
        try c.encodeIfPresent(proxyHeaders, forKey: .proxyHeaders)
    }
}

extension AddonStream.BehaviorHints.ProxyHeaders {
    private enum CodingKeys: String, CodingKey { case request }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Header values occasionally arrive as numbers/bools;
        // coerce per value instead of dropping every header
        // (the stream then 403s without them).
        if let strict = c.tolerantOptional([String: String].self,
                                           forKey: .request) {
            request = strict
        } else if let loose = c.tolerantOptional(
                [String: FlexibleHeaderValue].self,
                forKey: .request) {
            request = loose.compactMapValues(\.text)
        } else {
            request = nil
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(request, forKey: .request)
    }
}

/// One proxy-header value in whatever JSON type it arrived as.
private struct FlexibleHeaderValue: Decodable {
    var text: String?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let value = try? c.decode(String.self) {
            text = value
        } else if let number = try? c.decode(Double.self),
                  number.isFinite {
            text = number == number.rounded()
                && abs(number) < 9.0e15
                ? String(Int(number)) : String(number)
        } else if let flag = try? c.decode(Bool.self) {
            text = String(flag)
        } else {
            text = nil
        }
    }
}

extension MetaCastCredit {
    private enum CodingKeys: String, CodingKey {
        case name, role, photoURL, isDirector
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = c.tolerant(String.self, forKey: .name, default: "")
        role = c.tolerantOptional(String.self, forKey: .role)
        photoURL = c.tolerantOptional(String.self, forKey: .photoURL)
        isDirector = c.tolerant(Bool.self, forKey: .isDirector,
                                default: false)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(role, forKey: .role)
        try c.encodeIfPresent(photoURL, forKey: .photoURL)
        try c.encode(isDirector, forKey: .isDirector)
    }
}
