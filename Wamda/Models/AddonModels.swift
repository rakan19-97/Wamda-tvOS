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

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let name = try? single.decode(String.self) {
            self.name = name
            self.types = nil
            self.idPrefixes = nil
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        types = try c.decodeIfPresent([String].self, forKey: .types)
        idPrefixes = try c.decodeIfPresent([String].self, forKey: .idPrefixes)
    }

    /// Whether this resource should be queried for the given type/id.
    func matches(type: String, id: String) -> Bool {
        if let types, !types.isEmpty, !types.contains(type) { return false }
        if let idPrefixes, !idPrefixes.isEmpty,
           !idPrefixes.contains(where: { id.hasPrefix($0) }) { return false }
        return true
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
}

struct AddonManifest: Codable, Hashable {
    var id: String
    var version: String?
    var name: String
    var description: String?
    var logo: String?
    var types: [String]?
    var catalogs: [AddonCatalog]?
    var resources: [AddonResource]?

    func resource(named name: String) -> AddonResource? {
        resources?.first { $0.name == name }
    }
}

/// An add-on the user installed by importing its manifest URL.
/// The manifest is cached so the UI works before the first refresh.
struct InstalledAddon: Codable, Identifiable, Hashable {
    var manifestURL: String
    var manifest: AddonManifest
    var isEnabled: Bool = true

    var id: String { manifestURL }

    /// Base URL resources are requested from: manifest URL minus "/manifest.json".
    var baseURL: String {
        var url = manifestURL
        if url.hasSuffix("/manifest.json") {
            url = String(url.dropLast("/manifest.json".count))
        } else if url.hasSuffix("manifest.json") {
            url = String(url.dropLast("manifest.json".count))
        }
        while url.hasSuffix("/") { url.removeLast() }
        return url
    }
}

// MARK: - Meta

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
    }

    var resolvedIMDbID: String? {
        if let imdbID, imdbID.hasPrefix("tt") { return imdbID }
        return id.hasPrefix("tt") ? id : nil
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
        case videos, trailerStreams
        case imdbID = "imdb_id"
    }

    /// Best IMDb id for ratings lookups: explicit field, else a
    /// tt… meta id.
    var resolvedIMDbID: String? {
        if let imdbID, imdbID.hasPrefix("tt") { return imdbID }
        return id.hasPrefix("tt") ? id : nil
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

    /// Stable identity for lists; streams have no guaranteed ID in the protocol.
    var id: String {
        [name, title, url, infoHash].compactMap { $0 }.joined(separator: "|")
    }

    var displayName: String {
        let parts = [name, title].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? "Stream" : parts.joined(separator: " — ")
    }

    /// Only direct-URL streams play as-is. Hash-only streams need
    /// Debrid resolution first (no torrent engine in Wamda).
    var isPlayable: Bool {
        guard let url, let parsed = URL(string: url) else { return false }
        return parsed.scheme == "http" || parsed.scheme == "https"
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

struct CatalogResponse: Decodable {
    var metas: [MetaPreview]
    private enum CodingKeys: String, CodingKey { case metas }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        metas = c.tolerantLossy([MetaPreview].self, forKey: .metas)
    }
}

struct MetaResponse: Codable {
    var meta: MetaDetail
}

struct StreamResponse: Decodable {
    var streams: [AddonStream]
    private enum CodingKeys: String, CodingKey { case streams }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        streams = c.tolerantLossy([AddonStream].self, forKey: .streams)
    }
}

struct SubtitlesResponse: Decodable {
    var subtitles: [AddonSubtitle]
    private enum CodingKeys: String, CodingKey { case subtitles }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subtitles = c.tolerantLossy([AddonSubtitle].self,
                                    forKey: .subtitles)
    }
}

/// A list that decodes from ["Name", …] or [{"name": "Name"}, …].
struct FlexibleStringList: Codable, Hashable {
    var values: [String]

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let strings = try? c.decode([String].self) {
            values = strings
            return
        }
        struct Named: Decodable { var name: String? }
        if let objects = try? c.decode([Named].self) {
            values = objects.compactMap { $0.name }
            return
        }
        values = []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(values)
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
        if let d = try? c.decode(Double.self) {
            value = d
        } else if let s = try? c.decode(String.self), let d = Double(s) {
            value = d
        } else {
            throw DecodingError.dataCorruptedError(
                in: c, debugDescription: "Expected number or numeric string")
        }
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
        } else if let s = try? c.decode(String.self),
                  let i = Int(s.prefix(while: { $0.isNumber })) {
            value = i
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
        options = c.tolerantOptional([String].self, forKey: .options)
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
        case id, version, name, description, logo, types
        case catalogs, resources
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
        catalogs = c.contains(.catalogs)
            ? c.tolerantLossy([AddonCatalog].self, forKey: .catalogs)
            : nil
        resources = c.contains(.resources)
            ? c.tolerantLossy([AddonResource].self, forKey: .resources)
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
        try c.encodeIfPresent(catalogs, forKey: .catalogs)
        try c.encodeIfPresent(resources, forKey: .resources)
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
        name = c.tolerant(String.self, forKey: .name, default: "")
        poster = c.tolerantOptional(String.self, forKey: .poster)
        background = c.tolerantOptional(String.self, forKey: .background)
        logo = c.tolerantOptional(String.self, forKey: .logo)
        description = c.tolerantOptional(String.self,
                                         forKey: .description)
        releaseInfo = c.tolerantOptional(String.self,
                                         forKey: .releaseInfo)
        year = c.tolerantOptional(FlexibleInt.self, forKey: .year)
        imdbRating = c.tolerantOptional(FlexibleDouble.self,
                                        forKey: .imdbRating)
        runtime = c.tolerantOptional(String.self, forKey: .runtime)
        genres = c.tolerantOptional([String].self, forKey: .genres)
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
        name = c.tolerant(String.self, forKey: .name, default: "")
        poster = c.tolerantOptional(String.self, forKey: .poster)
        background = c.tolerantOptional(String.self, forKey: .background)
        logo = c.tolerantOptional(String.self, forKey: .logo)
        description = c.tolerantOptional(String.self,
                                         forKey: .description)
        releaseInfo = c.tolerantOptional(String.self,
                                         forKey: .releaseInfo)
        year = c.tolerantOptional(FlexibleInt.self, forKey: .year)
        imdbRating = c.tolerantOptional(FlexibleDouble.self,
                                        forKey: .imdbRating)
        runtime = c.tolerantOptional(String.self, forKey: .runtime)
        genres = c.tolerantOptional([String].self, forKey: .genres)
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
        case overview, description, thumbnail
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
