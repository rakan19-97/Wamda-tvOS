import Foundation

// MARK: - Stream parsing, ranking & smart auto-select
//
// Add-on streams carry almost everything in free-text name/title/
// description ("Movie.2024.2160p.UHD.BluRay.REMUX.DV.HDR.TrueHD.7.1
// 62.4 GB"). This parser extracts the signals Rakan cares about —
// quality, HDR flavour, remux, codec, audio, size, language hints —
// scores each stream against his ranking preferences, and powers the
// one-click تشغيل button plus sort/filter on the detail page.
// Nothing here assumes a particular add-on; unknown signals are neutral.

enum HDRKind: String, CaseIterable, Identifiable {
    case dolbyVision, hdr10Plus, hdr10, hlg, sdr, unknown
    var id: String { rawValue }
    var label: String {
        switch self {
        case .dolbyVision: return "Dolby Vision"
        case .hdr10Plus: return "HDR10+"
        case .hdr10: return "HDR10"
        case .hlg: return "HLG"
        case .sdr: return "SDR"
        case .unknown: return ""
        }
    }
    var isHDR: Bool {
        self == .dolbyVision || self == .hdr10Plus
            || self == .hdr10 || self == .hlg
    }
}

struct StreamInfo: Hashable {
    /// 4 = 2160p/4K, 3 = 1080p, 2 = 720p, 1 = 480p/SD, 0 = unknown.
    var qualityRank: Int = 0
    var qualityLabel: String = ""
    var hdr: HDRKind = .unknown
    var isRemux: Bool = false
    /// Source/quality type in English, exactly as shown on the
    /// stream card («الجودة: REMUX»): REMUX / BluRay / WEB-DL /
    /// WEBRip / HDTV / … Empty when the add-on didn't state it.
    var sourceLabel: String = ""
    var codecLabel: String = ""
    /// Primary audio (legacy single value: scoring, comparison
    /// table, server-memory signature).
    var audioLabel: String = ""
    /// Every audio format stated, English, in the order the
    /// add-on mentioned them («الصوت: Dolby Digital, DTS-HD MA»).
    var audioLabels: [String] = []
    /// Short audio badge for the card's top row (DTS-HD MA /
    /// Atmos / TrueHD / …); empty when no audio was stated.
    var audioBadgeLabel: String = ""
    /// Channel layout as stated («القنوات: 5.1»): 7.1 / 5.1 / 2.0.
    var audioChannels: String = ""
    /// Streaming platform stated by the add-on, English
    /// («المنصة: Movies Anywhere»); empty when not stated.
    var platformLabel: String = ""
    /// "Profile 7 FEL" / "Profile 8" / "Profile 5" hint.
    var dvProfileLabel: String = ""
    var sizeGB: Double? = nil
    var bitrateMbps: Double? = nil
    var languageHints: [String] = []
    var isCachedHint: Bool = false
    /// ⌛/⏳ stated by the add-on (not cached yet) — the card's
    /// server line shows ⌛ instead of ⚡.
    var isUncachedHint: Bool = false
    /// CAM/TS/screener-style source (excludable in auto-select).
    var isLowQualitySource: Bool = false

    /// Short badges explaining the stream (and why smart-play picked it).
    var badges: [String] {
        var result: [String] = []
        if !qualityLabel.isEmpty { result.append(qualityLabel) }
        if !sourceLabel.isEmpty {
            result.append(sourceLabel)
        } else if isRemux {
            result.append("REMUX")
        }
        if hdr != .unknown { result.append(hdr.label) }
        if !codecLabel.isEmpty { result.append(codecLabel) }
        if !audioLabel.isEmpty { result.append(audioLabel) }
        if let sizeGB {
            result.append(String(format: "%.1f GB", sizeGB))
        }
        return result
    }
}

enum StreamParser {
    /// Token-based parsing. The old substring search produced
    /// false positives everywhere: "fel" inside Fellowship
    /// meant Dolby Vision Profile 7, "hdr" inside HDRip meant
    /// HDR10, "cached" inside "uncached" meant cached, "720"
    /// inside "720 MB" meant 720p, and any BluRay encode was
    /// labelled REMUX. Signals now have to appear as whole
    /// release-name tokens (or token phrases), in order.
    static func parse(_ stream: AddonStream) -> StreamInfo {
        // Cap each field: add-on descriptions can be kilobytes
        // of prose/file lists, and parse runs per stream per
        // render. Signals live in the release name / first
        // lines; 2000 chars per field is generous.
        let text = [stream.name, stream.title, stream.description]
            .compactMap { $0 }
            .map { String($0.prefix(2000)) }
            .joined(separator: " ")
        let tokens = tokenize(text)
        let tokenSet = Set(tokens)
        func has(_ phrases: [String]) -> Bool {
            phrases.contains { phrase in
                // Single-token phrases (the overwhelming
                // majority) are a set lookup, not a scan.
                if !phrase.contains(" ") {
                    return tokenSet.contains(phrase)
                }
                return containsPhrase(
                    tokens, phrase.split(separator: " ")
                        .map(String.init))
            }
        }
        var info = StreamInfo()

        // Quality: a bare number only counts when it is not a
        // size/runtime value ("720 MB", "1080 min" are not
        // resolutions); the p-suffixed forms always count.
        func bareResolution(_ value: String) -> Bool {
            for (index, token) in tokens.enumerated()
            where token == value {
                let next = index + 1 < tokens.count
                    ? tokens[index + 1] : ""
                if !["mb", "gb", "mib", "gib", "min", "mins",
                     "minutes", "kbps", "mbps"].contains(next) {
                    return true
                }
            }
            return false
        }
        if has(["2160p", "4k", "uhd", "فوركي", "فور كي"])
            || bareResolution("2160") {
            info.qualityRank = 4; info.qualityLabel = "4K"
        } else if has(["1080p", "fhd"]) || bareResolution("1080") {
            info.qualityRank = 3; info.qualityLabel = "1080p"
        } else if has(["720p"]) || bareResolution("720") {
            info.qualityRank = 2; info.qualityLabel = "720p"
        } else if has(["480p", "360p", "sd"])
            || bareResolution("480") {
            info.qualityRank = 1; info.qualityLabel = "SD"
        }

        // HDR flavour (order matters: DV > HDR10+ > HDR10 > HLG).
        // A bare "profile 7" is not Dolby Vision evidence (HEVC
        // profiles exist too) — DV needs its own token.
        if has(["dolby vision", "dolbyvision", "dovi", "dv",
                "دولبي فيجن", "دولبي فيجين"]) {
            info.hdr = .dolbyVision
        } else if has(["hdr10+", "hdr10plus", "hdr10 plus"]) {
            info.hdr = .hdr10Plus
        } else if has(["hdr10", "hdr"]) {
            info.hdr = .hdr10
        } else if has(["hlg"]) {
            info.hdr = .hlg
        } else if has(["sdr"]) {
            info.hdr = .sdr
        }

        // Dolby Vision profile hint, only alongside actual DV
        // evidence ("fel" as a whole token, never Fellowship).
        if info.hdr == .dolbyVision {
            if has(["profile 7", "p7", "fel"]) {
                info.dvProfileLabel = "Profile 7 FEL"
            } else if has(["profile 8", "p8"]) {
                info.dvProfileLabel = "Profile 8"
            } else if has(["profile 5", "p5"]) {
                info.dvProfileLabel = "Profile 5"
            }
        }

        // REMUX means remux: a BluRay encode is not a remux
        // (this also gates the only-4K-remux auto filter).
        info.isRemux = has(["remux", "bdremux", "ريموكس"])

        // Source/quality type for the card («الجودة: …»),
        // English even in the Arabic UI. REMUX wins over the
        // BluRay it was ripped from, as on the reference card.
        if info.isRemux {
            info.sourceLabel = "REMUX"
        } else if has(["web-dl", "web dl", "webdl"]) {
            info.sourceLabel = "WEB-DL"
        } else if has(["webrip", "web-rip", "web rip"]) {
            info.sourceLabel = "WEBRip"
        } else if has(["bluray", "blu-ray", "blu ray", "uhd bd",
                       "bdrip", "brrip"]) {
            // BRRip/BDRip are BluRay encodes; keep their own
            // label below when stated, so check them first.
            if has(["brrip"]) {
                info.sourceLabel = "BRRip"
            } else if has(["bdrip"]) {
                info.sourceLabel = "BDRip"
            } else {
                info.sourceLabel = "BluRay"
            }
        } else if has(["hdtv"]) {
            info.sourceLabel = "HDTV"
        } else if has(["dvdrip"]) {
            info.sourceLabel = "DVDRip"
        } else if has(["hdrip"]) {
            info.sourceLabel = "HDRip"
        }

        // Video codec (whole tokens: "avc"/"av1" inside a hash
        // or a title word no longer counts).
        if has(["hevc", "h265", "h 265", "x265",
                "إتش إي في سي", "اتش اي في سي", "هيفيك"]) {
            info.codecLabel = "HEVC"
        } else if has(["av1"]) {
            info.codecLabel = "AV1"
        } else if has(["h264", "h 264", "x264", "avc"]) {
            info.codecLabel = "H.264"
        }

        // Audio: every format stated, English, in mention
        // order («الصوت: Dolby Digital, DTS-HD MA»); the card
        // badge is the strongest one. Arabic transliterations
        // included for add-ons that format descriptions in
        // Arabic («دولبي أتموس»).
        let audioFormats: [(label: String, needles: [String])] = [
            ("DTS-HD MA", ["dts-hd ma", "dts hd ma",
                           "dts-hd master", "dts hd master",
                           "dtshd ma", "dts-ma", "dts ma",
                           "ماستر أوديو", "ماستر اوديو"]),
            ("DTS:X", ["dts:x", "dts x", "dtsx"]),
            ("DTS-HD", ["dts-hd", "dts hd", "dtshd"]),
            ("TrueHD", ["truehd", "true hd"]),
            ("Atmos", ["atmos", "أتموس", "اتموس"]),
            ("E-AC-3", ["eac3", "e-ac-3", "ddp", "ddp5", "dd+",
                        "dd+5",
                        "dolby digital plus",
                        "دولبي ديجيتال بلس"]),
            ("Dolby Digital", ["dolby digital",
                               "دولبي ديجيتال", "ac3", "ac-3",
                               "dd5"]),
            ("DTS", ["dts", "دي تي إس"]),
            ("AAC", ["aac"]),
            ("FLAC", ["flac"]),
            ("Opus", ["opus"]),
        ]
        var firstIndexByToken: [String: Int] = [:]
        for (index, token) in tokens.enumerated()
        where firstIndexByToken[token] == nil {
            firstIndexByToken[token] = index
        }
        var foundAudio: [(label: String, position: Int)] = []
        for format in audioFormats {
            // A plainer format never duplicates a richer one
            // already found (DTS inside DTS-HD MA, Dolby
            // Digital inside Dolby Digital Plus).
            if format.label == "DTS",
               foundAudio.contains(where: {
                   $0.label.hasPrefix("DTS") }) { continue }
            if format.label == "DTS-HD",
               foundAudio.contains(where: {
                   $0.label == "DTS-HD MA" }) { continue }
            if format.label == "Dolby Digital",
               foundAudio.contains(where: {
                   $0.label == "E-AC-3" }) { continue }
            let positions = format.needles.compactMap { needle in
                needle.contains(" ")
                    ? phraseIndex(tokens, needle.split(
                        separator: " ").map(String.init))
                    : firstIndexByToken[needle]
            }
            if let position = positions.min() {
                foundAudio.append((format.label, position))
            }
        }
        // Atmos rides on TrueHD or E-AC-3: one combined label,
        // not the carrier listed beside it («الصوت: Dolby Atmos»).
        let hasAtmos = foundAudio.contains { $0.label == "Atmos" }
        if hasAtmos,
           let trueHD = foundAudio.firstIndex(
               where: { $0.label == "TrueHD" }) {
            foundAudio[trueHD].label = "TrueHD Atmos"
            foundAudio.removeAll { $0.label == "Atmos" }
        } else if hasAtmos {
            if let atmos = foundAudio.firstIndex(
                where: { $0.label == "Atmos" }) {
                foundAudio[atmos].label = "Dolby Atmos"
            }
            foundAudio.removeAll { $0.label == "E-AC-3" }
        }
        info.audioLabels = foundAudio
            .sorted { $0.position < $1.position }
            .map(\.label)
        // Badge/primary priority, strongest first.
        let badgePriority = ["DTS-HD MA", "DTS:X", "TrueHD Atmos",
                             "TrueHD", "Dolby Atmos", "DTS-HD",
                             "E-AC-3", "Dolby Digital", "DTS",
                             "AAC", "FLAC", "Opus"]
        let primary = badgePriority.first {
            info.audioLabels.contains($0)
        } ?? ""
        info.audioBadgeLabel = primary == "Dolby Atmos"
            || primary == "TrueHD Atmos" ? "Atmos" : primary
        // Legacy single value (scoring/comparison/signature)
        // keeps its old spellings where they existed.
        info.audioLabel = primary == "Dolby Digital" ? "AC-3"
            : primary == "Dolby Atmos" ? "Atmos" : primary
        info.audioChannels = parseChannels(text)
        info.platformLabel = parsePlatform(text: text,
                                           tokens: tokens)

        info.sizeGB = parseSizeGB(text)
        info.bitrateMbps = parseBitrateMbps(text)
        // "uncached" must win over the "cached" inside it.
        info.isUncachedHint = has(["uncached", "not cached"])
            || text.contains("⌛") || text.contains("⏳")
        // "instant" alone is marketing prose ("instant
        // streaming"), not a cache state.
        info.isCachedHint = !info.isUncachedHint
            && (has(["cached"]) || text.contains("⚡"))
        // Bare "cam" is a title word as often as a source
        // (the film "Cam"); camrip/hdcam carry the signal.
        info.isLowQualitySource = has([
            "hdcam", "camrip", "hdts", "telesync",
            "screener", "dvdscr", "workprint"])
            // A bare "ts" token only counts with no stated
            // resolution beside it (initials/title words).
            || (has(["ts"]) && info.qualityRank == 0)

        // Language hints (best-effort from title text)
        // Bare "ar"/"en" are aspect-ratio / initials tokens
        // in release names, not language evidence.
        let languageWords: [(String, [String])] = [
            ("ar", ["arabic", "عربي", "ara"]),
            ("en", ["english", "eng"]),
            ("multi", ["multi", "dual audio", "dual-audio"])
        ]
        for (code, words) in languageWords where has(words) {
            info.languageHints.append(code)
        }
        return info
    }

    /// Release-name tokens: lowercased, split on anything that
    /// is not a letter/digit, keeping `-`, `+` and `:` inside a
    /// token so web-dl / hdr10+ / dts:x / e-ac-3 stay whole.
    /// Arabic words tokenize the same way.
    static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        func flush() {
            let token = current.trimmingCharacters(
                in: CharacterSet(charactersIn: "-+:"))
            if !token.isEmpty { tokens.append(token) }
            current = ""
        }
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar)
                || scalar == "-" || scalar == "+"
                || scalar == ":" {
                current.unicodeScalars.append(scalar)
            } else {
                flush()
            }
        }
        flush()
        return tokens
    }

    private static func phraseIndex(_ tokens: [String],
                                    _ phrase: [String]) -> Int? {
        guard !phrase.isEmpty, phrase.count <= tokens.count
        else { return nil }
        for start in 0...(tokens.count - phrase.count)
        where tokens[start] == phrase[0] {
            var matched = true
            for offset in 1..<phrase.count
            where tokens[start + offset] != phrase[offset] {
                matched = false
                break
            }
            if matched { return start }
        }
        return nil
    }

    private static func containsPhrase(_ tokens: [String],
                                       _ phrase: [String]) -> Bool {
        phraseIndex(tokens, phrase) != nil
    }

    /// Channel layout («القنوات: 5.1») from the raw text —
    /// tokens lose the dot. A rating ("5.1/10"), a size
    /// ("5.1 GB") or a version is not a channel layout;
    /// "DD5.1" (no separator) still counts.
    // Regexes compiled once: parse() runs per stream, and
    // recompiling three patterns each time dominated it.
    nonisolated(unsafe) private static let channelsRegex =
        try? NSRegularExpression(
            pattern: #"(?<![0-9.])(7\.1|5\.1|2\.1|2\.0|1\.0)(?![0-9./])(?!\s*(?:GB|MB|GiB|MiB|%))"#,
            options: [.caseInsensitive])
    nonisolated(unsafe) private static let sizeRegex =
        try? NSRegularExpression(
            pattern: #"(\d+(?:[.,]\d+)?)\s*(GiB|GB|MiB|MB|قيقا|غيغا|جيجا|ميغا)(?![A-Za-z])"#,
            options: [.caseInsensitive])
    nonisolated(unsafe) private static let bitrateRegex =
        try? NSRegularExpression(
            pattern: #"(\d+(?:[.,]\d+)?)\s*(Mbps|Mb/s|Mbit)"#,
            options: [.caseInsensitive])

    private static func parseChannels(_ text: String) -> String {
        guard let regex = channelsRegex,
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else { return "" }
        return String(text[range])
    }

    /// Platform stated by the add-on («المنصة: Movies Anywhere»),
    /// English. Explicit names first, then the release-name
    /// source tags (NF / AMZN / DSNP / ATVP / MA …); a bare
    /// "MA" only counts once DTS-HD MA is excluded — i.e. an
    /// "ma" token not immediately preceded by a DTS token.
    private static func parsePlatform(text: String,
                                      tokens: [String]) -> String {
        // «المنصة: Movies Anywhere» — take the Latin words the
        // add-on itself wrote after the Arabic label.
        if let label = text.range(of: "المنصة:") {
            let rest = text[label.upperBound...]
            var words: [String] = []
            for word in rest.split(
                whereSeparator: { $0.isWhitespace }).prefix(3) {
                // Latin platform words only; stop at the next
                // Arabic label/line.
                guard word.allSatisfy({
                    $0.isASCII && ($0.isLetter || $0 == "+"
                                   || $0 == "&")
                }) else { break }
                words.append(String(word))
            }
            if !words.isEmpty {
                return words.joined(separator: " ")
            }
        }
        func has(_ phrases: [String]) -> Bool {
            phrases.contains {
                containsPhrase(tokens, $0.split(separator: " ")
                    .map(String.init))
            }
        }
        let platforms: [(label: String, needles: [String])] = [
            ("Movies Anywhere", ["movies anywhere"]),
            ("Netflix", ["netflix", "nf"]),
            ("Disney+", ["disney+", "disney plus", "dsnp"]),
            ("Apple TV+", ["apple tv+", "apple tv plus", "atvp"]),
            // Bare "amazon" is prose ("available on Amazon")
            // as often as a source tag; amzn is the tag.
            ("Prime Video", ["prime video", "amzn"]),
            ("Max", ["hbo max", "hmax"]),
            ("Hulu", ["hulu"]),
            ("Paramount+", ["paramount+", "paramount plus",
                            "pmtp"]),
            ("Peacock", ["peacock", "pcok"]),
            ("iTunes", ["itunes"]),
        ]
        for platform in platforms where has(platform.needles) {
            return platform.label
        }
        for (index, token) in tokens.enumerated() where token == "ma" {
            let previous = index > 0 ? tokens[index - 1] : ""
            // "MA" is the Movies Anywhere source tag only in
            // release-tag position (MA.WEB-DL / MA.WEBRip);
            // elsewhere it is a word/initials, and after DTS
            // it is DTS-HD MA audio.
            let next = index + 1 < tokens.count
                ? tokens[index + 1] : ""
            if !previous.hasPrefix("dts"),
               ["web-dl", "webdl", "webrip", "web-rip"]
                   .contains(next) {
                return "Movies Anywhere"
            }
        }
        return ""
    }

    private static func parseSizeGB(_ text: String) -> Double? {
        // "62.4 GB", "62,4GB", "850 MB", "1.2 GiB", "71.2 قيقا".
        // The unit must end the token: "25 Mbps" is a bitrate,
        // not 25 MB. When several sizes are stated (sample +
        // main file), the largest is the stream's size.
        guard let regex = sizeRegex else { return nil }
        var best: Double?
        for match in regex.matches(
            in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let valueRange = Range(match.range(at: 1),
                                         in: text),
                  let unitRange = Range(match.range(at: 2),
                                        in: text),
                  let value = Double(text[valueRange]
                    .replacingOccurrences(of: ",", with: "."))
            else { continue }
            let unit = text[unitRange].lowercased()
            let gb = unit.hasPrefix("m") || unit.hasPrefix("مي")
                ? value / 1024 : value
            // A single stream file past ~250 GB is a storage/
            // bundle figure in prose, not this stream's size.
            if gb > 0, gb < 250 {
                best = max(best ?? 0, gb)
            }
        }
        return best
    }

    private static func parseBitrateMbps(_ text: String) -> Double? {
        guard let regex = bitrateRegex,
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              let valueRange = Range(match.range(at: 1), in: text),
              let value = Double(text[valueRange]
                .replacingOccurrences(of: ",", with: "."))
        else { return nil }
        // Past ~200 Mbps it is a connection-speed figure in
        // prose, not a stream bitrate.
        return value > 0 && value < 200 ? value : nil
    }
}

/// One stream plus its parsed info and smart score.
struct RankedStream: Identifiable {
    /// Add-on identity (its manifest URL — `InstalledAddon.id`),
    /// NOT the display name: two installed add-ons can share a
    /// name (e.g. two AIOStreams configs), and grouping/identity
    /// by name merged their streams into one group and collided
    /// row IDs. `addonName` remains for display/server memory.
    var addonID: String
    var addonName: String
    var stream: AddonStream
    var info: StreamInfo
    var score: Double
    /// Server-memory signature, precomputed once at rank time
    /// (the detail page compares it on every render).
    var signature: String = ""
    var id: String { addonID + "|" + stream.id }
}

enum StreamRanker {
    /// Playable now, or resolvable via the configured Debrid
    /// provider (auto picks additionally require debridAutoResolve;
    /// a manual tap may always resolve — see DetailView).
    static func isAutoCandidate(stream: AddonStream,
                                settings: CustomizationSettings)
        -> Bool {
        stream.isPlayable
            || (stream.isDebridResolvable
                && settings.debridProvider != .none
                && settings.debridAutoResolve)
    }

    /// Scores a stream against the user's ranking preferences.
    /// Higher is better. Streams that can neither play nor be
    /// Debrid-resolved score -infinity.
    static func score(info: StreamInfo, stream: AddonStream,
                      settings: CustomizationSettings) -> Double {
        guard stream.isPlayable
                || (stream.isDebridResolvable
                    && settings.debridProvider != .none)
        else { return -.infinity }
        var score = 0.0
        // Debrid resolution adds latency/uncertainty vs a direct
        // link of the same quality.
        if !stream.isPlayable { score -= 5 }

        // Quality vs preference
        let wantedRank: Int?
        switch settings.preferredQuality {
        case .auto: wantedRank = nil
        case .uhd4k: wantedRank = 4
        case .fullHD: wantedRank = 3
        case .hd: wantedRank = 2
        }
        if let wantedRank {
            if info.qualityRank == wantedRank {
                score += 40
            } else if info.qualityRank > wantedRank {
                score += 25 - Double(info.qualityRank - wantedRank) * 4
            } else if info.qualityRank > 0 {
                score -= Double(wantedRank - info.qualityRank) * 18
            }
        } else {
            score += Double(info.qualityRank) * 14
        }

        if info.isRemux {
            score += settings.preferRemuxStreams ? 30 : 6
        }

        // HDR: Rakan's LG C2 does Dolby Vision/HDR10/HLG, not HDR10+
        // (HDR10+ still plays its HDR10 base layer, so it ranks as HDR10).
        switch info.hdr {
        case .dolbyVision:
            score += settings.preferDolbyVision ? 30 : 14
        case .hdr10Plus, .hdr10:
            score += 18
        case .hlg:
            score += 12
        case .sdr, .unknown:
            break
        }

        // Audio codec preference
        let audio = info.audioLabel.lowercased()
        switch settings.preferredAudioCodec {
        case .trueHD where audio.contains("truehd"): score += 14
        case .dts where audio.contains("dts"): score += 14
        case .eac3 where audio.contains("e-ac-3"): score += 14
        case .auto:
            if audio.contains("truehd") { score += 10 }
            else if audio.contains("dts-hd") || audio.contains("dts:x") {
                score += 8
            } else if audio.contains("atmos") { score += 7 }
            else if !audio.isEmpty { score += 3 }
        default:
            break
        }

        // Preferred audio language hint in the title
        let preferred = settings.preferredAudioLanguage.lowercased()
        if preferred != "original" {
            if info.languageHints.contains(preferred)
                || info.languageHints.contains("multi") {
                score += 10
            }
        }

        // Size cap: over the cap is a heavy penalty, not a hard exclude,
        // so one-click play still works when nothing else exists.
        if settings.maxStreamSizeGB > 0, let size = info.sizeGB {
            if size > settings.maxStreamSizeGB {
                score -= 60 + (size - settings.maxStreamSizeGB)
            } else {
                score += 4
            }
        }

        // Direct links with proxy headers cannot go to Infuse; slight
        // penalty only when Infuse is the chosen player.
        if settings.playerPreference == .externalInfuse,
           !stream.requestHeaders.isEmpty {
            score -= 25
        }

        // Preferred HDR type for auto-select.
        switch settings.autoPreferredHDR {
        case .any: break
        case .dolbyVision where info.hdr == .dolbyVision: score += 16
        case .hdr10 where info.hdr == .hdr10 || info.hdr == .hdr10Plus:
            score += 16
        case .hdr10Plus where info.hdr == .hdr10Plus: score += 16
        case .sdr where info.hdr == .sdr || info.hdr == .unknown:
            score += 8
        default: break
        }
        if info.isLowQualitySource { score -= 35 }

        if info.isCachedHint { score += 5 }
        if info.codecLabel == "HEVC" || info.codecLabel == "AV1" {
            score += 2
        }
        return score
    }

    /// Streams in exactly the order the add-ons returned them
    /// (group order = installed order, order inside a group =
    /// the add-on's own/filter order), scored but NOT
    /// reordered. Exact duplicates from the same add-on (same
    /// URL, or same infoHash+fileIdx) collapse to their first
    /// occurrence; the same stream from a different add-on is
    /// a different entry and stays.
    static func rank(
        groups: [(addon: InstalledAddon, streams: [AddonStream])],
        settings: CustomizationSettings
    ) -> [RankedStream] {
        var ranked: [RankedStream] = []
        var seen: Set<String> = []
        for group in groups {
            for stream in group.streams {
                let key = group.addon.id + "|" + stream.dedupKey
                guard seen.insert(key).inserted else { continue }
                let info = StreamParser.parse(stream)
                ranked.append(RankedStream(
                    addonID: group.addon.id,
                    addonName: group.addon.manifest.name,
                    stream: stream,
                    info: info,
                    score: score(info: info, stream: stream,
                                 settings: settings),
                    signature: signature(
                        addonName: group.addon.manifest.name,
                        info: info)))
            }
        }
        return ranked
    }

    /// Applies the chosen sort order. Only an explicitly chosen
    /// order reorders anything: `.addonOrder` (the default)
    /// returns the add-ons' order untouched, and quality/size
    /// ties keep that order too (Swift's sort is stable) rather
    /// than falling back to the smart score. `.smart` remains
    /// available as an explicit choice.
    static func sorted(_ ranked: [RankedStream],
                       order: StreamSortOrder) -> [RankedStream] {
        switch order {
        case .smart:
            return ranked.sorted { $0.score > $1.score }
        case .quality:
            return ranked.sorted {
                $0.info.qualityRank > $1.info.qualityRank
            }
        case .size:
            return ranked.sorted {
                ($0.info.sizeGB ?? -1) > ($1.info.sizeGB ?? -1)
            }
        case .addonOrder:
            return ranked
        }
    }

    /// Hard auto-select filters (settings): quality window,
    /// only-4K-remux, exclude CAM/TS/SD, max file size.
    /// A stated quality window requires positive evidence:
    /// unknown quality used to slip past both the minimum
    /// (auto-playing below the floor the user set) and the
    /// maximum (auto-playing a possible 4K over a bandwidth
    /// cap). Unknown SIZE still passes the size cap — many
    /// add-ons omit it, and the score penalty covers the rest.
    static func passesAutoFilters(info: StreamInfo,
                                  settings: CustomizationSettings)
        -> Bool {
        if settings.autoOnly4KRemux {
            guard info.qualityRank == 4, info.isRemux else {
                return false
            }
        }
        if settings.autoMinQualityRank > 0,
           info.qualityRank < settings.autoMinQualityRank {
            return false
        }
        if settings.autoMaxQualityRank < 4,
           info.qualityRank == 0
            || info.qualityRank > settings.autoMaxQualityRank {
            return false
        }
        if settings.autoExcludeLowQuality,
           info.isLowQualitySource || info.qualityRank == 1 {
            return false
        }
        if settings.maxStreamSizeGB > 0, let size = info.sizeGB,
           size > settings.maxStreamSizeGB {
            return false
        }
        return true
    }

    /// The one-click smart pick: best playable stream that also
    /// passes the auto-select quality filters, if any.
    static func best(
        groups: [(addon: InstalledAddon, streams: [AddonStream])],
        settings: CustomizationSettings
    ) -> RankedStream? {
        rank(groups: groups, settings: settings)
            .filter {
                isAutoCandidate(stream: $0.stream,
                                settings: settings)
                    && passesAutoFilters(info: $0.info,
                                         settings: settings)
            }
            .enumerated()
            .max { ($0.element.score, -$0.offset)
                < ($1.element.score, -$1.offset) }?.element
    }

    /// Best playable stream ignoring auto filters (for explaining
    /// "nothing matched your filters" while offering manual choice).
    static func bestIgnoringFilters(
        groups: [(addon: InstalledAddon, streams: [AddonStream])],
        settings: CustomizationSettings
    ) -> RankedStream? {
        rank(groups: groups, settings: settings)
            .filter {
                isAutoCandidate(stream: $0.stream,
                                settings: settings)
            }
            .enumerated()
            .max { ($0.element.score, -$0.offset)
                < ($1.element.score, -$1.offset) }?.element
    }

    /// Stable signature for server memory (no expiring URL).
    static func signature(addonName: String, info: StreamInfo) -> String {
        [addonName, info.qualityLabel,
         info.isRemux ? "remux" : "web", info.hdr.rawValue,
         info.codecLabel, info.audioLabel]
            .joined(separator: "|")
    }
}
