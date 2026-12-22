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
    var codecLabel: String = ""
    var audioLabel: String = ""
    /// "Profile 7 FEL" / "Profile 8" / "Profile 5" hint.
    var dvProfileLabel: String = ""
    var sizeGB: Double? = nil
    var bitrateMbps: Double? = nil
    var languageHints: [String] = []
    var isCachedHint: Bool = false
    /// CAM/TS/screener-style source (excludable in auto-select).
    var isLowQualitySource: Bool = false

    /// Short badges explaining the stream (and why smart-play picked it).
    var badges: [String] {
        var result: [String] = []
        if !qualityLabel.isEmpty { result.append(qualityLabel) }
        if isRemux { result.append("Remux") }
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
    static func parse(_ stream: AddonStream) -> StreamInfo {
        let text = [stream.name, stream.title, stream.description]
            .compactMap { $0 }.joined(separator: " ")
        let lower = " " + text.lowercased()
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: "-") + " "
        var info = StreamInfo()

        // Quality
        if containsAny(lower, ["2160", "4k", "uhd"]) {
            info.qualityRank = 4; info.qualityLabel = "4K"
        } else if containsAny(lower, ["1080", "fhd"]) {
            info.qualityRank = 3; info.qualityLabel = "1080p"
        } else if containsAny(lower, ["720"]) {
            info.qualityRank = 2; info.qualityLabel = "720p"
        } else if containsAny(lower, ["480", "360", " sd "]) {
            info.qualityRank = 1; info.qualityLabel = "SD"
        }

        // HDR flavour (order matters: DV > HDR10+ > HDR10 > HLG)
        if containsAny(lower, ["dolby vision", "dolbyvision", "dovi",
                               " dv ", "dv hdr", "profile 7", "profile 8",
                               "p7 fel", "dv p"]) {
            info.hdr = .dolbyVision
        } else if containsAny(lower, ["hdr10+", "hdr10plus", "hdr10 plus"]) {
            info.hdr = .hdr10Plus
        } else if containsAny(lower, ["hdr10", " hdr ", "hdr "]) {
            info.hdr = .hdr10
        } else if containsAny(lower, ["hlg"]) {
            info.hdr = .hlg
        } else if containsAny(lower, [" sdr "]) {
            info.hdr = .sdr
        }

        // Dolby Vision profile hint from the stream title, for
        // the stats overlay (screenshot-verifiable FEL handling).
        if containsAny(lower, ["profile 7", "p7 fel", "fel"]) {
            info.dvProfileLabel = "Profile 7 FEL"
        } else if containsAny(lower, ["profile 8", "p8"]) {
            info.dvProfileLabel = "Profile 8"
        } else if containsAny(lower, ["profile 5", "p5"]) {
            info.dvProfileLabel = "Profile 5"
        }

        info.isRemux = containsAny(lower, ["remux", "bluray", "blu-ray",
                                           "bdremux", "uhd bd"])

        // Video codec
        if containsAny(lower, ["hevc", "h265", "h 265", "x265"]) {
            info.codecLabel = "HEVC"
        } else if containsAny(lower, ["av1"]) {
            info.codecLabel = "AV1"
        } else if containsAny(lower, ["h264", "h 264", "x264", "avc"]) {
            info.codecLabel = "H.264"
        }

        // Audio
        if containsAny(lower, ["truehd", "true hd"]) {
            info.audioLabel = containsAny(lower, ["atmos"])
                ? "TrueHD Atmos" : "TrueHD"
        } else if containsAny(lower, ["dts-hd", "dts hd", "dtshd", "dts-ma"]) {
            info.audioLabel = "DTS-HD"
        } else if containsAny(lower, ["dts:x", "dts x", "dtsx"]) {
            info.audioLabel = "DTS:X"
        } else if containsAny(lower, ["atmos"]) {
            info.audioLabel = "Atmos"
        } else if containsAny(lower, ["eac3", "e-ac-3", "ddp", "dd+"]) {
            info.audioLabel = "E-AC-3"
        } else if containsAny(lower, ["ac3", " dd ", "dolby digital"]) {
            info.audioLabel = "AC-3"
        } else if containsAny(lower, ["dts"]) {
            info.audioLabel = "DTS"
        } else if containsAny(lower, ["aac"]) {
            info.audioLabel = "AAC"
        } else if containsAny(lower, ["flac"]) {
            info.audioLabel = "FLAC"
        }

        info.sizeGB = parseSizeGB(text)
        info.bitrateMbps = parseBitrateMbps(text)
        info.isCachedHint = containsAny(lower, ["cached", "⚡", "instant"])
        info.isLowQualitySource = containsAny(lower, [
            "hdcam", "camrip", " cam ", "hdts", " telesync",
            " ts ", "screener", " dvdscr", "workprint"])

        // Language hints (best-effort from title text)
        let languageWords: [(String, [String])] = [
            ("ar", ["arabic", "عربي", " ar ", " ara "]),
            ("en", ["english", " eng ", " en "]),
            ("multi", ["multi", "dual audio", "dual-audio"])
        ]
        for (code, words) in languageWords
        where containsAny(lower, words) {
            info.languageHints.append(code)
        }
        return info
    }

    private static func containsAny(_ text: String,
                                    _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }

    private static func parseSizeGB(_ text: String) -> Double? {
        // "62.4 GB", "62,4GB", "850 MB", "1.2 GiB"
        let pattern = #"(\d+(?:[.,]\d+)?)\s*(GiB|GB|MiB|MB)\b"#
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              let valueRange = Range(match.range(at: 1), in: text),
              let unitRange = Range(match.range(at: 2), in: text),
              let value = Double(text[valueRange]
                .replacingOccurrences(of: ",", with: "."))
        else { return nil }
        let unit = text[unitRange].lowercased()
        return unit.hasPrefix("m") ? value / 1024 : value
    }

    private static func parseBitrateMbps(_ text: String) -> Double? {
        let pattern = #"(\d+(?:[.,]\d+)?)\s*(Mbps|Mb/s|Mbit)"#
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              let valueRange = Range(match.range(at: 1), in: text),
              let value = Double(text[valueRange]
                .replacingOccurrences(of: ",", with: "."))
        else { return nil }
        return value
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
                                 settings: settings)))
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
    /// Unknown quality/size passes (never punish missing data),
    /// except only-4K-remux which requires positive evidence.
    static func passesAutoFilters(info: StreamInfo,
                                  settings: CustomizationSettings)
        -> Bool {
        if settings.autoOnly4KRemux {
            guard info.qualityRank == 4, info.isRemux else {
                return false
            }
        }
        if settings.autoMinQualityRank > 0, info.qualityRank > 0,
           info.qualityRank < settings.autoMinQualityRank {
            return false
        }
        if info.qualityRank > settings.autoMaxQualityRank {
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
            .max { $0.score < $1.score }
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
            .max { $0.score < $1.score }
    }

    /// Stable signature for server memory (no expiring URL).
    static func signature(addonName: String, info: StreamInfo) -> String {
        [addonName, info.qualityLabel,
         info.isRemux ? "remux" : "web", info.hdr.rawValue,
         info.codecLabel, info.audioLabel]
            .joined(separator: "|")
    }
}
