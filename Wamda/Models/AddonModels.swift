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

    /// Which installed add-on produced this item (set client-side, not decoded).
    var sourceManifestURL: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, type, name, poster, background, logo, description
        case releaseInfo, year, imdbRating, runtime, genres, certification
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

    var asPreview: MetaPreview {
        MetaPreview(
            id: id, type: type, name: name, poster: poster,
            background: background, logo: logo, description: description,
            releaseInfo: releaseInfo, year: year, imdbRating: imdbRating,
            runtime: runtime, genres: genres, certification: certification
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

struct CatalogResponse: Codable {
    var metas: [MetaPreview]
}

struct MetaResponse: Codable {
    var meta: MetaDetail
}

struct StreamResponse: Codable {
    var streams: [AddonStream]
}

struct SubtitlesResponse: Codable {
    var subtitles: [AddonSubtitle]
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
