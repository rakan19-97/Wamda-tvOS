import SwiftUI
import AVKit
import Combine
import UIKit
import AetherEngine

// MARK: - Engine abstraction
//
// Wamda has two playback engines:
//
// 1. Native (AVPlayerViewController) — the fast path for streams Apple
//    already handles: HLS, MP4/MOV with H.264/HEVC, Dolby Vision
//    Profile 5 / 8.1, E-AC-3 Atmos. System UI, system HDR handling.
//
// 2. Remux (AetherEngine 7.84.0) — FFmpeg demux + VideoToolbox decode +
//    AVPlayer presentation. This is the priority engine for heavy 4K UHD
//    remux files: MKV, Dolby Vision Profile 7 (FEL folded into the
//    Profile 8.1 RPU via the DolbyVisionFelCurves trait), HDR10/HLG,
//    TrueHD/DTS/DTS-HD decoded internally and downmixed for TV speakers
//    (Rakan's LG C2 does not decode DTS), PGS/ASS subtitles.
//
// Unlike VLCKit/libmpv, AetherEngine keeps Apple's Dolby Vision / HDR /
// Match Content handling intact instead of tone-mapping around it.
// See SPEC.md → Remux support for the full matrix and licensing notes.

enum PlayerEngineKind: String, CaseIterable, Identifiable {
    case native   // AVPlayer — HLS/MP4, DV P5/P8.1, E-AC-3 Atmos
    case remux    // AetherEngine — MKV/remux, DV P7, TrueHD/DTS, PGS
    var id: String { rawValue }

    var other: PlayerEngineKind { self == .native ? .remux : .native }
}

/// Everything an engine needs to start playback.
struct PlaybackRequest: Identifiable, Hashable {
    var id: String { stream.id + "|" + videoID }
    var stream: AddonStream
    var title: String
    var subtitleLine: String = ""
    var type: String
    var videoID: String
    /// Title id (for Trakt identity + continue-watching); defaults to
    /// the video id for movies.
    var metaID: String? = nil
    var poster: String? = nil
    /// Resume position in seconds (from local/Trakt progress × runtime),
    /// seeded into the engine on first load.
    var resumeSeconds: Double = 0
    var subtitles: [AddonSubtitle] = []
    /// Genres for viewing statistics.
    var genres: [String] = []
    /// Trailer playback: no progress/watched/Trakt/stats recording.
    var isTrailer: Bool = false
    /// A next episode exists, so تخطي النهاية can jump straight to it.
    var hasNextEpisode: Bool = false
    /// A previous episode exists (player previous-episode control).
    var hasPreviousEpisode: Bool = false
    /// Subtitle file chosen in اختيار ملف الترجمة (remembered per
    /// title); nil = automatic preferred-language sync.
    var preferredSubtitleURL: String? = nil
    var preferredSubtitleTrackName: String? = nil
}

/// Live playback statistics for the overlay. Values the engine cannot
/// measure directly are labelled estimates in the UI.
struct PlaybackStats: Equatable {
    var bitrateMbps: Double? = nil
    var bitrateIsEstimate: Bool = true
    var resolutionLabel: String = ""
    var codecLabel: String = ""
    var hdrLabel: String = ""
    /// DV profile + FEL handling, for screenshot verification.
    var dvDetailLabel: String = ""
    var bufferSeconds: Double? = nil
    var droppedFrames: Int? = nil
}

/// Finite/clamped numeric guard: engine clocks, parsed stream
/// facts and stored settings can all carry NaN/inf, and
/// Int(NaN) traps. Every time/fraction/speed entering state
/// or a label goes through here.
func wamdaFinite(_ value: Double, fallback: Double = 0) -> Double {
    value.isFinite ? value : fallback
}
func wamdaClamped(_ value: Double, _ low: Double,
                  _ high: Double, fallback: Double = 0) -> Double {
    min(max(wamdaFinite(value, fallback: fallback), low), high)
}

/// Language-code matching for audio/subtitle preferences.
/// Add-on and container metadata spell languages many ways
/// ("ar", "ara", "ar-SA", "Arabic", "العربية"), so match on
/// whole tokens / known aliases — never a raw substring, which
/// matched "ar" inside unrelated words. "original" means the
/// viewer asked us NOT to force a language, so it matches
/// nothing here; explicit user picks bypass this check.
func wamdaLanguageMatches(_ candidate: String?,
                          preferred: String) -> Bool {
    let pref = preferred.lowercased()
    guard pref != "original", let candidate else { return false }
    let aliases: Set<String>
    switch pref {
    case "ar": aliases = ["ar", "ara", "arabic", "العربية", "عربي"]
    case "en": aliases = ["en", "eng", "english"]
    default: aliases = [pref]
    }
    let tokens = candidate.lowercased()
        .split(whereSeparator: { !$0.isLetter })
        .map(String.init)
    return tokens.contains { aliases.contains($0) }
}

enum SleepTimerOption: Equatable {
    case off
    case minutes(Int)
    case endOfEpisode

    var next: SleepTimerOption {
        switch self {
        case .off: return .minutes(15)
        case .minutes(15): return .minutes(30)
        case .minutes(30): return .minutes(45)
        case .minutes(45): return .minutes(60)
        case .minutes(60): return .minutes(90)
        case .minutes(90): return .endOfEpisode
        default: return .off
        }
    }
}

enum PlayerEngineSelector {
    /// Containers AVPlayer handles well natively.
    private static let nativeExtensions: Set<String> = ["m3u8", "mp4", "mov", "m4v"]
    /// Containers that need the remux engine.
    private static let remuxExtensions: Set<String> = [
        "mkv", "avi", "wmv", "flv", "webm", "ts", "m2ts", "mpg", "mpeg", "3gp", "iso"
    ]
    /// Title/description hints that a stream needs the remux engine
    /// even when the URL hides the container (common with debrid-style
    /// direct links) or wraps it in MP4/MOV. AVPlayer cannot decode
    /// TrueHD, any DTS flavour, or FLAC-in-MP4 reliably, cannot show
    /// PGS bitmap subtitles, has no AV1/VP9 hardware decode on
    /// current Apple TV, and cannot present Dolby Vision Profile 7
    /// (UHD Blu-ray FEL) — AetherEngine handles all of these, so any
    /// of these hints wins over a native-looking extension. Generic
    /// "DV"/"HDR" alone does NOT force remux: a DV P5/P8.1 WEB-DL
    /// MP4 is exactly AVPlayer's fast path, and a real P7 remux
    /// virtually always also says REMUX/BluRay/TrueHD/FEL.
    private static let remuxHints: [String] = [
        "remux", "bdremux", "truehd", "true hd", " dts", "dts-", "dts ", " pgs ", "pgs ",
        "profile 7", "dv p7", "p7 fel", " fel ", "bluray", "blu-ray",
        "uhd bd", " flac ", " av1 ", " vp9 ", " mkv ", " m2ts "
    ]

    static func select(
        for stream: AddonStream,
        preference: PlayerPreference
    ) -> PlayerEngineKind {
        switch preference {
        case .native: return .native
        case .wideCompat: return .remux
        case .externalInfuse:
            // DetailView intercepts this preference and opens Infuse
            // instead of PlayerView. If PlayerView is reached anyway
            // (e.g. Infuse unavailable), the remux engine is the
            // closest internal equivalent.
            return .remux
        case .auto:
            guard let urlString = stream.url,
                  let url = URL(string: urlString),
                  ["http", "https"].contains(
                      url.scheme?.lowercased() ?? "")
            else { return .remux }
            let ext = url.pathExtension.lowercased()
            if ext == "m3u8" { return .native }          // HLS → AVPlayer
            if remuxExtensions.contains(ext) { return .remux }
            // Debrid links often hide the container in the path/query
            // (…/dl/<token>?file=Movie.mkv) or only in the stream
            // title, so search the decoded URL plus name/title/
            // description for a remux container anywhere.
            let decodedURL = urlString.removingPercentEncoding
                ?? urlString
            let hintText = " " + ([stream.name, stream.title,
                                   stream.description]
                .compactMap { $0 } + [decodedURL])
                .joined(separator: " ").lowercased() + " "
            for remuxExt in remuxExtensions
            where hintText.contains(".\(remuxExt)") {
                return .remux
            }
            if remuxHints.contains(where: { hintText.contains($0) }) {
                return .remux
            }
            // Parsed title facts (StreamRanking): a labelled remux or
            // TrueHD/DTS audio track needs AetherEngine even inside
            // MP4/MOV; a very large file is a remux in all but name.
            let info = StreamParser.parse(stream)
            let audio = info.audioLabel.lowercased()
            if info.isRemux || audio.contains("truehd")
                || audio.contains("dts") {
                return .remux
            }
            if let sizeGB = info.sizeGB, sizeGB.isFinite,
               sizeGB >= 25 {
                return .remux
            }
            if nativeExtensions.contains(ext) { return .native }
            // Unknown container with no extension: direct-file links are
            // usually MKV remuxes, and remux playback is the priority.
            // PlayerView falls back to AVPlayer if this load fails.
            return .remux
        }
    }
}

// MARK: - External player (Infuse)

/// Opens a stream in Infuse via its documented x-callback-url API
/// (Firecore support: "API for Third-Party Apps & Services", available
/// on Apple TV with Infuse 8.4.7+):
///   infuse://x-callback-url/play?url=<encoded>&position=<seconds>
///     &filename=<name>&sub=<encoded subtitle URL>
///     &x-success=wamda://success&x-error=wamda://error
///
/// Honest limitations:
/// - Add-on proxy headers (behaviorHints.proxyHeaders) cannot be passed
///   through the URL API, so streams that require custom headers may
///   fail in Infuse while working in Wamda's internal engines.
/// - Progress bridges through Trakt, not the URL API: Infuse scrobbles
///   to Trakt (same account in both apps; two-way sync in Infuse needs
///   Infuse Pro) and Wamda pulls it back on return. Matching depends
///   on IMDb/TMDB ids being present on the title.
/// - Infuse must be installed on the Apple TV.
enum ExternalPlayerService {
    static var isInfuseAvailable: Bool {
        guard let url = URL(string: "infuse://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    /// Builds the Infuse play URL with every query value percent-encoded.
    /// Warning callers must show BEFORE opening Infuse when the
    /// stream needs proxy headers (they cannot be forwarded).
    static func headersWarning(hasProxyHeaders: Bool) -> String? {
        hasProxyHeaders
            ? "هذا الرابط يحتاج هيدرز خاصة ما تنتقل لـ Infuse، فممكن يفشل هناك. مشغّل Wamda الداخلي يدعمها."
            : nil
    }

    static func infuseURL(
        streamURL: String,
        positionSeconds: Int? = nil,
        filename: String? = nil,
        subtitleURL: String? = nil,
        durationSeconds: Int? = nil,
        hasProxyHeaders: Bool = false
    ) -> URL? {
        // hasProxyHeaders cannot be forwarded; it is accepted so
        // callers surface headersWarning instead of silently
        // handing Infuse a stream that will 403.
        _ = hasProxyHeaders
        guard let parsed = URL(string: streamURL),
              ["http", "https"].contains(
                  parsed.scheme?.lowercased() ?? "")
        else { return nil }
        var pairs: [(String, String)] = [("url", streamURL)]
        if let positionSeconds, positionSeconds > 0 {
            // Clamp: never resume at/past the credits or beyond
            // a sane runtime; >=95% restarts from the beginning.
            var position = min(positionSeconds, 12 * 3600)
            if let durationSeconds, durationSeconds > 0 {
                if Double(position)
                    >= Double(durationSeconds) * 0.95 {
                    position = 0
                } else {
                    position = min(position,
                                   max(durationSeconds - 10, 0))
                }
            }
            if position > 0 {
                pairs.append(("position", String(position)))
            }
        }
        if let filename, !filename.isEmpty {
            pairs.append(("filename",
                          String(filename.prefix(200))))
        }
        if let subtitleURL, !subtitleURL.isEmpty {
            pairs.append(("sub", subtitleURL))
        }
        pairs.append(("x-success", "wamda://success"))
        pairs.append(("x-error", "wamda://error"))

        let query = pairs
            .map { "\($0.0)=\(percentEncode($0.1))" }
            .joined(separator: "&")
        return URL(string: "infuse://x-callback-url/play?\(query)")
    }

    /// Opens Infuse. Returns false when Infuse is not installed or the
    /// system refused the URL, so the caller can explain in Arabic.
    @MainActor
    static func openInInfuse(
        streamURL: String,
        positionSeconds: Int? = nil,
        filename: String? = nil,
        subtitleURL: String? = nil,
        durationSeconds: Int? = nil,
        hasProxyHeaders: Bool = false
    ) async -> Bool {
        guard isInfuseAvailable,
              let url = infuseURL(
                streamURL: streamURL,
                positionSeconds: positionSeconds,
                filename: filename,
                subtitleURL: subtitleURL,
                durationSeconds: durationSeconds,
                hasProxyHeaders: hasProxyHeaders)
        else { return false }
        return await UIApplication.shared.open(url)
    }

    private static func percentEncode(_ value: String) -> String {
        // Encode everything that could break the query string, including
        // characters URLComponents leaves alone (&, =, +, ?, #).
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}


// MARK: - Skip segments (المقدمة / الملخص / النهاية)

enum SkipSegmentKind: String, Hashable {
    case recap    // الملخص — previously on
    case intro    // المقدمة — opening titles
    case outro    // النهاية — credits
}

/// A resolved skip segment for the current playback.
/// Detection priority: stream chapter/metadata markers, then learned
/// per-show timings, then sensible defaults. `isDefault` segments are
/// only ever offered as a manual button — auto-skip never guesses.
struct SkipSegment: Equatable {
    /// Where the timing came from. Only `.chapter` timings are
    /// ground truth worth learning from: learning from a
    /// `.default` guess (or re-learning a `.learned` mark)
    /// poisons the per-show marks with our own assumptions.
    enum Source: Equatable { case chapter, learned, `default` }
    var kind: SkipSegmentKind
    /// Button shows while currentTime is inside [windowStart, windowEnd).
    var windowStart: Double
    var windowEnd: Double
    /// Seek destination when skipped (outro: near the very end).
    var targetSeconds: Double
    var source: Source = .default
    var isDefault: Bool { source == .default }
}

// MARK: - Player chrome layout + seek previews + remote presses
//
// One geometry for the slim glass control bar so the host's skip
// pill can sit DIRECTLY above the bar's right edge and the
// audio / subtitles / source row directly below it, all sharing
// the same centred column width.
enum PlayerChromeLayout {
    static let barMaxWidth: CGFloat = 1540
    static let barHeight: CGFloat = 212
    static let belowRowHeight: CGFloat = 46
    static let belowRowSpacing: CGFloat = 10
    static let bottomPadding: CGFloat = 40
    /// Skip pill bottom inset while the bar is on screen: exactly
    /// one small gap above the bar's top edge.
    static var skipBottomPaddingVisible: CGFloat {
        bottomPadding + belowRowHeight + belowRowSpacing
            + barHeight + 12
    }
    /// Skip pill bottom inset while the bar is hidden (platform
    /// position, low in the corner); it glides up over the bar
    /// when any remote press brings the bar back.
    static let skipBottomPaddingHidden: CGFloat = 52
}

/// Best-effort seek-preview thumbnails.
///
/// AetherEngine exposes no frame/thumbnail API to the host, so
/// previews come from AVAssetImageGenerator over the same URL +
/// add-on headers. That works for AVFoundation-readable containers
/// (MP4/MOV/HLS); for MKV remuxes the probe finds no video track
/// and previews disable themselves for the session instead of
/// competing with playback bandwidth — the time bubble still
/// shows. Fluidity while scrubbing:
/// - only the LATEST target is ever decoded (prior work cancels),
/// - the previous frame stays on screen until its replacement
///   lands (no flicker / blank bubble),
/// - decode tolerance stays tight (<=3 s) whatever the scrub
///   speed, and a frame is only shown while the bubble target
///   is within 5 s of the frame's ACTUAL time — the picture
///   must match the time printed under it, not lag a whole
///   fast-scrub step behind it,
/// - frames cache in 2-second buckets with their actual times
///   and the next bucket in the scrub direction is prefetched,
///   so steady scrubbing mostly hits cache.
@MainActor
final class SeekThumbnailProvider: ObservableObject {
    @Published private(set) var image: CGImage?
    /// Actual presentation time of `image` (the generator may
    /// land on a nearby keyframe). The bubble hides the frame
    /// when this drifts too far from the scrub target.
    @Published private(set) var imageTime: Double?

    private var asset: AVURLAsset?
    private var generator: AVAssetImageGenerator?
    private var configuredURL: URL?
    private var cache: [Int: (image: CGImage, time: Double)] = [:]
    private var task: Task<Void, Never>?
    private var generation = 0
    private var probed = false
    private var unavailable = false

    nonisolated init() {}

    func configure(url: URL, headers: [String: String]) {
        // MKV/remux containers: never open a second connection
        // competing with playback for bandwidth. AVFoundation
        // cannot read them anyway; the time bubble still shows.
        let remuxExts: Set<String> = ["mkv", "avi", "wmv", "flv",
            "webm", "ts", "m2ts", "mpg", "mpeg", "3gp", "iso"]
        if remuxExts.contains(url.pathExtension.lowercased()) {
            cancel(); unavailable = true; configuredURL = url
            image = nil; imageTime = nil; cache = [:]
            return
        }
        guard configuredURL != url || asset == nil else { return }
        // New stream: nothing from the previous title may leak
        // into this one's bubble (frames, probe verdict).
        cancel()
        cache = [:]
        image = nil
        imageTime = nil
        probed = false
        unavailable = false
        configuredURL = url
        let asset = headers.isEmpty
            ? AVURLAsset(url: url)
            : AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": headers])
        self.asset = asset
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        self.generator = generator
    }

    /// Request the frame at `time`. `tolerance` (seconds) widens
    /// with scrub speed; `direction`/`step` drive prefetch of the
    /// next landing spot so the following press is instant.
    func request(time: Double, tolerance: Double,
                 direction: Double, step: Double) {
        guard !unavailable, generator != nil,
              time.isFinite, time >= 0 else { return }
        generation += 1
        let token = generation
        let bucket = Self.bucket(for: time)
        if let cached = cache[bucket] {
            image = cached.image
            imageTime = cached.time
        }
        task?.cancel()
        // One generator, one request at a time: cancel any
        // in-flight decode so a stale frame cannot land after
        // (or mutate tolerances under) the latest request.
        generator?.cancelAllCGImageGeneration()
        task = Task { [weak self] in
            guard let self else { return }
            if self.cache[bucket] == nil {
                await self.loadFrame(at: time, bucket: bucket,
                                     tolerance: tolerance,
                                     token: token, publish: true)
            }
            // Prefetch where the next same-direction press lands.
            guard token == self.generation, direction != 0,
                  step > 0 else { return }
            let nextTime = time + direction * step
            guard nextTime >= 0 else { return }
            let nextBucket = Self.bucket(for: nextTime)
            if self.cache[nextBucket] == nil {
                await self.loadFrame(at: nextTime,
                                     bucket: nextBucket,
                                     tolerance: tolerance,
                                     token: token, publish: false)
            }
        }
    }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        generator?.cancelAllCGImageGeneration()
        image = nil
        imageTime = nil
    }

    private func loadFrame(at time: Double, bucket: Int,
                           tolerance: Double, token: Int,
                           publish: Bool) async {
        guard let asset, let generator, !unavailable,
              token == generation else { return }
        if !probed {
            probed = true
            let tracks = try? await asset
                .loadTracks(withMediaType: .video)
            if tracks?.isEmpty != false {
                // MKV/remux the AVFoundation stack cannot read:
                // stop here, once, instead of range-requesting
                // against the playing stream on every scrub.
                unavailable = true
                return
            }
        }
        // Tight tolerance regardless of scrub speed: a frame
        // 30 s from the labelled target is a wrong preview,
        // not a fluid one.
        let tightTolerance = min(max(tolerance, 0.5), 3)
        let toleranceTime = CMTime(seconds: tightTolerance,
                                   preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = toleranceTime
        generator.requestedTimeToleranceAfter = toleranceTime
        guard let result = try? await generator.image(
            at: CMTime(seconds: time, preferredTimescale: 600)
        ) else { return }
        let actualTime = result.actualTime.seconds
        guard actualTime.isFinite,
              abs(actualTime - time) <= tightTolerance + 2
        else { return }
        cache[bucket] = (result.image, actualTime)
        trimCache(around: bucket)
        if publish, token == generation {
            image = result.image
            imageTime = actualTime
        }
    }

    private func trimCache(around bucket: Int) {
        while cache.count > 24,
              let farthest = cache.keys.max(by: {
                  abs($0 - bucket) < abs($1 - bucket)
              }) {
            cache.removeValue(forKey: farthest)
        }
    }

    private static func bucket(for time: Double) -> Int {
        Int((wamdaClamped(time, 0, 12 * 3600) / 2).rounded())
    }
}

/// Any-remote-press observer: a non-consuming gesture recognizer
/// on the window that reports select / play-pause / arrow presses
/// the moment they begin, wherever focus currently sits (hidden
/// anchor, skip pill, transport edge, tools). It fails itself
/// immediately and never cancels the real press, so focus
/// movement and button activation proceed untouched; the proven
/// focus/move/play-pause paths still run alongside it. Menu is
/// deliberately excluded: Menu keeps its hide-then-exit meaning.
private final class RemotePressGestureRecognizer:
    UIGestureRecognizer {
    var onPress: ((UIPress.PressType) -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func pressesBegan(_ presses: Set<UIPress>,
                               with event: UIPressesEvent?) {
        let watched: Set<UIPress.PressType> = [
            .select, .playPause,
            .upArrow, .downArrow, .leftArrow, .rightArrow
        ]
        for press in presses where watched.contains(press.type) {
            onPress?(press.type)
        }
        state = .failed
    }
}

private struct RemotePressObserver: UIViewRepresentable {
    var onPress: (UIPress.PressType) -> Void

    final class Coordinator: NSObject,
        UIGestureRecognizerDelegate {
        var onPress: (UIPress.PressType) -> Void
        private var recognizer: RemotePressGestureRecognizer?
        private var detached = false

        init(onPress: @escaping (UIPress.PressType) -> Void) {
            self.onPress = onPress
        }

        func attach(to view: UIView) {
            guard !detached, recognizer == nil,
                  let window = view.window else { return }
            let recognizer = RemotePressGestureRecognizer(
                target: nil, action: nil)
            recognizer.onPress = { [weak self] type in
                self?.onPress(type)
            }
            recognizer.delegate = self
            window.addGestureRecognizer(recognizer)
            self.recognizer = recognizer
        }

        func detach() {
            detached = true
            if let recognizer {
                recognizer.view?.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPress: onPress)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        DispatchQueue.main.async { coordinator.attach(to: view) }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onPress = onPress
        let coordinator = context.coordinator
        DispatchQueue.main.async { coordinator.attach(to: uiView) }
    }

    static func dismantleUIView(_ uiView: UIView,
                                coordinator: Coordinator) {
        coordinator.detach()
    }
}

// MARK: - Player screen (engine host + fallback ladder)

struct PlayerView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let request: PlaybackRequest
    /// Next/previous episode (transport buttons, and تخطي النهاية
    /// for next): the detail page closes this player, selects
    /// that episode and auto-plays the «إعداداتي» match. Nil when
    /// there is no such episode.
    var onNextEpisode: (() -> Void)? = nil
    var onPreviousEpisode: (() -> Void)? = nil

    @State private var engineOverride: PlayerEngineKind?
    @State private var didFallback = false
    @State private var resumeSeconds: Double
    /// Resume position at entry (sanitized in onAppear).
    /// Skip-default windows derive from this, NOT the live
    /// resumeSeconds, which advances with the playhead and
    /// made the default intro target chase currentTime + 85.
    @State private var initialResumeSeconds: Double

    init(request: PlaybackRequest,
         onNextEpisode: (() -> Void)? = nil,
         onPreviousEpisode: (() -> Void)? = nil) {
        self.request = request
        self.onNextEpisode = onNextEpisode
        self.onPreviousEpisode = onPreviousEpisode
        _resumeSeconds = State(initialValue: request.resumeSeconds)
        _initialResumeSeconds = State(
            initialValue: request.resumeSeconds)
    }
    @State private var failureMessage: String?
    @State private var failureMessageTask: Task<Void, Never>?
    /// Engine views mount only after onAppear has sanitized
    /// the resume position and loaded speed/offsets: mounting
    /// first raced those (native started at 1x and at a
    /// completed title's credits before the fix-ups ran).
    @State private var engineReady = false
    /// True once the CURRENT engine has reported progress;
    /// gates the pause emblem and clears the fallback banner.
    @State private var currentEngineProgressed = false
    // Player extras: speed, sleep timer, offsets, stats overlay.
    @StateObject private var nativeController = NativePlaybackController()
    @State private var speed: Double = 1.0
    @State private var sleepOption: SleepTimerOption = .off
    @State private var sleepDeadline: Date?
    @State private var showTools = false
    @State private var showStats = false
    @State private var stats = PlaybackStats()
    @State private var subtitleOffsetMs: Int = 0
    @State private var audioOffsetMs: Int = 0
    @State private var extrasLoaded = false
    @State private var pauseCommand = 0
    @State private var watchedSeconds: Double = 0
    @State private var lastProgressTime: Double?
    // Trakt scrobble state (throttled; see recordProgress/onDisappear).
    @State private var scrobbleStarted = false
    @State private var lastScrobbleCheckpoint: Date = .distantPast
    @State private var lastFraction: Double = 0
    // Pause card / finish time / cinema
    @State private var currentSeconds: Double = 0
    @State private var durationSeconds: Double = 0
    @State private var lastProgressAt = Date()
    @State private var isPaused = false
    // Skip segments (المقدمة / الملخص / النهاية)
    @State private var chapterSegments: [SkipSegment] = []
    @State private var autoSkippedSegments: Set<SkipSegmentKind> = []
    @State private var dismissedSegments: Set<SkipSegmentKind> = []
    @State private var remuxSeekTarget: Double = 0
    @State private var remuxSeekNonce: Int = 0
    // Subtitle sync (مزامنة الترجمة)
    @State private var subtitleToast: Bool? = nil
    @State private var subtitleToastTask: Task<Void, Never>?
    @State private var subtitleSyncAttempted = false
    @State private var embeddedSubtitleLabels: [String] = []
    @State private var activeSubtitleLabel: String?
    @State private var subtitleSelectionName: String?
    @State private var subtitleSelectionNonce: Int = 0
    @State private var chosenSubtitleURL: String?
    // Controls chrome (item 28): visible on entry / any press, hides
    // after a few seconds; Menu hides first, exits second.
    @State private var controlsVisible = true
    @State private var controlsHideTask: Task<Void, Never>?
    @State private var togglePlayNonce = 0
    // Smooth exit (Infuse-like): fade to black first, tear
    // the engine down under the black, then dismiss — see
    // exitPlayer. isExiting also locks out chrome/failure
    // handling once the exit starts.
    @State private var isExiting = false
    @State private var remuxStopNonce = 0
    /// Generation isolation: bumped on fallback/exit so async
    /// work (subtitle sync, chapter load, failure banner) from
    /// a dead engine/presentation cannot act on the new one.
    @State private var playbackGeneration = 0
    @State private var exitGeneration = 0
    @State private var subtitleSyncTask: Task<Void, Never>?
    @State private var bothEnginesFailed = false
    @State private var lastProgressWriteAt = Date.distantPast
    @State private var lastWrittenFraction: Double = -1
    @State private var didMarkWatched = false
    @State private var pendingSeekTarget: Double?
    @State private var pendingSeekAt = Date.distantPast
    @State private var didHandleEnd = false
    @State private var engineMountGeneration = 0
    @FocusState private var hiddenAnchorFocused: Bool
    @FocusState private var skipButtonFocused: Bool

    private var traktIdentity: TraktIdentity? {
        TraktIdentity.parse(videoID: request.videoID,
                            metaID: request.metaID, type: request.type)
    }

    private var engine: PlayerEngineKind {
        engineOverride ?? PlayerEngineSelector.select(
            for: request.stream, preference: store.settings.playerPreference)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // Any remote press brings the control bar back and
            // restarts its hide timer, wherever focus sits.
            // Exception: Select on the skip pill while chrome is
            // hidden must reach the pill itself (showing chrome
            // on press-begin would steal its focus before the
            // press lands); the skip action shows chrome itself.
            RemotePressObserver { type in
                if type == .select, !controlsVisible,
                   activeSkipSegment != nil {
                    return
                }
                showControls()
            }
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
            if !engineReady {
                Color.black.ignoresSafeArea()
            } else if let urlString = request.stream.url, let url = URL(string: urlString) {
                switch engine {
                case .native:
                    NativePlayerView(
                        url: url,
                        headers: request.stream.requestHeaders,
                        hdrHintLabel: Self.nativeHDRHint(request.stream),
                        startPosition: resumeSeconds,
                        controller: nativeController,
                        speed: speed,
                        preferredAudioLanguage:
                            store.settings.preferredAudioLanguage,
                        preferredSubtitleLanguage:
                            store.settings.preferredSubtitleLanguage,
                        controlsVisible: controlsVisible,
                        matchContentEnabled:
                            store.settings.matchContentEnabled,
                        onProgress: { time, duration in
                            recordProgress(currentTime: time,
                                           duration: duration,
                                           from: .native)
                        },
                        onFailure: { handleFailure(of: .native) },
                        onStats: { if engine == .native { stats = $0 } },
                        onPlayingChange: { playing in
                            if engine == .native, engineReady {
                                isPaused = !playing
                            }
                        }
                    )
                    .ignoresSafeArea()
                    .id(engineMountGeneration)
                case .remux:
                    RemuxPlayerView(
                        request: request,
                        url: url,
                        startPosition: resumeSeconds,
                        speed: speed,
                        subtitleOffsetMs: subtitleOffsetMs,
                        audioOffsetMs: audioOffsetMs,
                        pauseCommand: pauseCommand,
                        togglePlayNonce: togglePlayNonce,
                        controlsVisible: controlsVisible,
                        onInteraction: { showControls() },
                        seekTarget: remuxSeekTarget,
                        seekNonce: remuxSeekNonce,
                        subtitleSelectionName: subtitleSelectionName,
                        subtitleSelectionNonce: subtitleSelectionNonce,
                        onSubtitleTracks: { labels, active in
                            embeddedSubtitleLabels = labels
                            activeSubtitleLabel = active
                        },
                        onProgress: { time, duration in
                            recordProgress(currentTime: time,
                                           duration: duration,
                                           from: .remux)
                        },
                        onFailure: { handleFailure(of: .remux) },
                        onPlayingChange: { playing in
                            if engine == .remux, engineReady {
                                isPaused = !playing
                            }
                        },
                        stopNonce: remuxStopNonce,
                        onNextEpisode: onNextEpisode.map {
                            next in { exitPlayer(next) }
                        },
                        onPreviousEpisode:
                            onPreviousEpisode.map {
                                previous in
                                { exitPlayer(previous) }
                            },
                        onClose: { exitPlayer { dismiss() } },
                        onStats: { if engine == .remux { stats = $0 } }
                    )
                    .ignoresSafeArea()
                    .id(engineMountGeneration)
                }
            } else {
                unplayableView
            }

            // Invisible focus anchor while chrome is hidden, so any
            // remote press lands somewhere we can react to (show
            // controls) instead of triggering an invisible button.
            if !controlsVisible, activeSkipSegment == nil {
                Button { showControls() } label: {
                    Color.clear.frame(maxWidth: .infinity,
                                      maxHeight: .infinity)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
                .focused($hiddenAnchorFocused)
                .opacity(0.01)
                // Move handling lives ONLY on this hidden anchor:
                // a player-wide onMoveCommand competed with focus
                // movement between transport controls. While
                // chrome is hidden, left/right seek and show the
                // bar; up/down just show it. The time bar is
                // always LTR (start at the left in both
                // languages), so left = back, right = forward.
                .onMoveCommand { direction in
                    switch direction {
                    case .left:
                        seekPlayback(by: -10)
                    case .right:
                        seekPlayback(by: 10)
                    default:
                        break
                    }
                    showControls()
                }
            }

            // Pause emblem cancelled by Rakan — do not display.
            skipSegmentOverlay
            subtitleSyncToast
            toolsOverlay
                .opacity(controlsVisible ? 1 : 0)
                .focusable(controlsVisible)
                .disabled(!controlsVisible)
                .allowsHitTesting(controlsVisible)
            if showStats, controlsVisible,
               !store.cinemaModeActive { statsOverlay }
            // Remux shows remaining / ends-at in the row under
            // its glass bar; the badge remains for the native
            // (AVKit) path, which has no custom bar.
            if engine == .native, controlsVisible,
               !request.isTrailer {
                VStack(alignment: .leading, spacing: 6) {
                    Spacer()
                    Text(request.title)
                        .font(.system(size: 44, weight: .heavy))
                        .foregroundColor(.white).lineLimit(1)
                    if !request.subtitleLine.isEmpty {
                        Text(request.subtitleLine)
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundColor(.white.opacity(0.85))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 90).padding(.bottom, PlayerChromeLayout.skipBottomPaddingVisible)
                .shadow(color: .black.opacity(0.8), radius: 8, y: 2)
                .allowsHitTesting(false)
            }
            if engine == .native, durationSeconds > 0,
               !request.isTrailer {
                finishTimeBadge
                    .opacity(controlsVisible ? 1 : 0)
            }
            // Exit fade: picture + chrome dissolve to black
            // over 0.25 s before teardown/dismissal, so
            // leaving an episode never cuts abruptly to a
            // black hang (see exitPlayer).
            Color.black
                .ignoresSafeArea()
                .opacity(isExiting ? 1 : 0)
                .animation(.easeInOut(duration: 0.25),
                           value: isExiting)
                .allowsHitTesting(false)
            if let failureMessage, !isExiting {
                VStack {
                    Text(failureMessage)
                        .font(.system(size: 27, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 32)
                        .padding(.vertical, 16)
                        .frostedGlass(cornerRadius: 16)
                    Spacer()
                }
                .padding(.horizontal, 90)
                .padding(.top, 60)
                .allowsHitTesting(bothEnginesFailed)
            }
            if bothEnginesFailed, !isExiting {
                VStack {
                    Spacer()
                    Button(store.tr("إعادة المحاولة", "Retry")) {
                        retryAfterFailure()
                    }
                    .font(.system(size: 27, weight: .semibold))
                    .buttonStyle(SnowyGlassFocusButtonStyle(
                        cornerRadius: 14, scale: 1.06))
                    .foregroundColor(.white)
                }
                .padding(.bottom, 120)
            }
        }
        .background(Color.black)
        // Menu first hides the chrome, a second Menu (chrome
        // already hidden) exits. No player-wide onMoveCommand:
        // it competed with transport focus movement; showing
        // the bar is driven by focus changes, button presses,
        // play/pause, and the hidden anchor's move handler.
        .onPlayPauseCommand {
            showControls()
            // AVKit toggles play/pause itself on the native path;
            // the remux surface has no system handling, so drive it.
            if engine == .remux { togglePlayNonce += 1 }
        }
        .onExitCommand {
            guard !isExiting else { return }
            if showTools || controlsVisible {
                hideControls()
            } else {
                exitPlayer { dismiss() }
            }
        }
        .onChange(of: isPaused) { paused in
            if paused { showControls() }
        }
        .onChange(of: activeSkipSegment?.kind) { kind in
            // Platform behaviour: focus lands on تخطي when it
            // appears while chrome is hidden, so Select just works.
            if kind != nil, !controlsVisible {
                skipButtonFocused = true
            }
        }
        .onAppear {
            showControls()
            store.isPlaybackActive = true
            store.cinemaModeActive = store.settings.cinemaModeEnabled
            guard !extrasLoaded else {
                engineReady = true
                return
            }
            extrasLoaded = true
            speed = wamdaClamped(
                store.settings.defaultPlaybackSpeed, 0.5, 2,
                fallback: 1)
            resumeSeconds = wamdaClamped(
                resumeSeconds, 0, 12 * 3600)
            showStats = store.settings.showPlaybackStats
                && !store.cinemaModeActive
            subtitleOffsetMs = min(max(store.subtitleOffsetMs(
                videoID: request.videoID), -5000), 5000)
            audioOffsetMs = min(max(store.audioOffsetMs(
                videoID: request.videoID), -5000), 5000)
            chosenSubtitleURL = request.preferredSubtitleURL
            subtitleSelectionName = request.preferredSubtitleTrackName
            // Resume-after-complete: a stored fraction at/over
            // the completion threshold (legacy saves kept
            // ~0.97) must restart from the beginning, not
            // reopen on the credits and instantly re-complete.
            if !request.isTrailer,
               let fraction = store.activeProfile
                   .progress[request.videoID],
               fraction.isFinite, fraction >= 0.95 {
                resumeSeconds = 0
            }
            initialResumeSeconds = resumeSeconds
            engineReady = true
        }
        .task {
            // Sleep-timer watchdog (minute options).
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                // Pause detection fallback (engines also report
                // play/pause directly): progress stopped
                // advancing. Threshold must exceed the native
                // 1 s progress tick plus jitter — at 2.5 s
                // against the old 5 s tick the pause emblem
                // blinked on/off during normal playback.
                if durationSeconds > 0, currentEngineProgressed,
                   !isExiting,
                   Date().timeIntervalSince(lastProgressAt) > 8,
                   lastFraction < 0.99 {
                    if !isPaused { isPaused = true }
                }
                if let sleepDeadline, Date() >= sleepDeadline {
                    self.sleepDeadline = nil
                    sleepOption = .off
                    pausePlayback()
                }
            }
        }
        .task { await loadChapterSegments() }
        .onDisappear {
            playbackGeneration += 1
            exitGeneration += 1
            controlsHideTask?.cancel()
            failureMessageTask?.cancel()
            subtitleToastTask?.cancel()
            subtitleSyncTask?.cancel()
            store.isPlaybackActive = false
            store.cinemaModeActive = false
            guard !request.isTrailer else { return }
            flushProgressWrite()
            store.recordWatchSession(
                videoID: request.videoID, metaID: request.metaID,
                type: request.type, name: request.title,
                genres: request.genres, seconds: watchedSeconds,
                completed: lastFraction >= 0.95)
            // Exit scrobble: >=90% counts as watched on Trakt; below
            // that, pause saves the playback position for Infuse/Wamda.
            guard scrobbleStarted, !store.isGuestMode,
                  traktIdentity != nil,
                  lastFraction.isFinite, lastFraction > 0
            else { return }
            store.trakt.scrobble(
                lastFraction >= 0.9 ? .stop : .pause,
                identity: traktIdentity,
                progressPercent: wamdaClamped(
                    lastFraction, 0, 1) * 100)
        }
    }

    /// One automatic fallback to the other engine; after that, stop and
    /// explain instead of looping. Manual preference is respected first,
    /// fallback only happens on an actual load failure.
    private func handleFailure(of failed: PlayerEngineKind) {
        // Never resurrect/swap engines mid-exit, and ignore a
        // late failure from the engine we already left (it
        // must not declare "both failed" over a fallback that
        // is playing fine).
        guard !isExiting, failed == engine else { return }
        guard !didFallback else {
            bothEnginesFailed = true
            showControls()
            showFailureMessage(store.tr(
                "تعذّر تشغيل هذا الرابط بالمشغّلين. جرّب رابطًا آخر أو تحقق من الشبكة — ملفات الريمكس الثقيلة تحتاج اتصالًا سلكيًا سريعًا.",
                "This stream failed in both players. Try another stream or check the network — heavy remux files need a fast wired connection."))
            return
        }
        didFallback = true
        playbackGeneration += 1
        engineMountGeneration += 1
        subtitleSyncTask?.cancel()
        flushProgressWrite()
        engineOverride = failed.other
        // Per-engine state resets so the fallback engine gets
        // its own subtitle selection, stats and pause state
        // instead of inheriting the dead engine's.
        currentEngineProgressed = false
        subtitleSyncAttempted = false
        embeddedSubtitleLabels = []
        activeSubtitleLabel = nil
        stats = PlaybackStats()
        isPaused = false
        didHandleEnd = false
        pendingSeekTarget = nil
        lastProgressTime = nil
        lastProgressAt = Date()
        showFailureMessage(failed == .remux
            ? store.tr("تعذّر التشغيل بمشغّل الريمكس، جارٍ التجربة بالمشغّل السريع…",
                       "Remux player failed; trying the fast player…")
            : store.tr("تعذّر التشغيل بالمشغّل السريع، جارٍ التجربة بمشغّل الريمكس…",
                       "Fast player failed; trying the remux player…"))
    }

    /// Manual recovery after both engines failed: restart the
    /// ladder from the selector's engine at the saved resume.
    private func retryAfterFailure() {
        guard bothEnginesFailed, !isExiting else { return }
        bothEnginesFailed = false
        didFallback = false
        playbackGeneration += 1
        engineMountGeneration += 1
        subtitleSyncTask?.cancel()
        currentEngineProgressed = false
        subtitleSyncAttempted = false
        didHandleEnd = false
        isPaused = false
        lastProgressAt = Date()
        engineOverride = nil
        clearFailureMessage()
        showControls()
    }

    /// Write the latest fraction now (exit/fallback), bypassing
    /// the recordProgress write throttle.
    private func flushProgressWrite() {
        guard !request.isTrailer, durationSeconds > 0,
              lastFraction.isFinite, lastFraction > 0,
              lastFraction != lastWrittenFraction else { return }
        lastWrittenFraction = lastFraction
        lastProgressWriteAt = Date()
        store.setProgress(
            videoID: request.videoID,
            fraction: lastFraction >= 0.95 ? 0 : lastFraction,
            metaID: request.metaID, type: request.type,
            name: request.title, poster: request.poster)
    }

    /// Failure/fallback banner with a lifetime: it clears as
    /// soon as the (fallback) engine reports progress, and
    /// auto-dismisses after 8 s either way — it used to stay
    /// on screen for the whole episode.
    private func showFailureMessage(_ message: String) {
        failureMessage = message
        failureMessageTask?.cancel()
        failureMessageTask = Task {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            failureMessage = nil
        }
    }

    private func clearFailureMessage() {
        failureMessageTask?.cancel()
        failureMessageTask = nil
        failureMessage = nil
    }

    /// Smooth episode exit, Infuse-style — order matters:
    ///   1. Pause immediately (audio stops now, last frame
    ///      freezes) and lock the chrome out.
    ///   2. Fade picture + chrome to black over 0.25 s.
    ///      The old path dismissed instantly (or, from the
    ///      remux close button, stopped the engine first),
    ///      so the surface cut to black and hung there
    ///      while teardown + the TV's Match Content mode
    ///      switch ran on screen.
    ///   3. Only once black: tear the engine down (remux
    ///      stop / native item release) so the display-
    ///      criteria restore starts under the black cover.
    ///   4. Dismiss with animations disabled — no cover
    ///      slide over black; the detail page is simply
    ///      there when the mode switch settles.
    /// `action` is dismiss, or next/previous episode (which
    /// closes this player the same way). Re-entry is locked.
    private func exitPlayer(_ action: @escaping () -> Void) {
        guard !isExiting else { return }
        exitGeneration += 1
        playbackGeneration += 1
        let generation = exitGeneration
        controlsHideTask?.cancel()
        subtitleSyncTask?.cancel()
        subtitleToastTask?.cancel()
        flushProgressWrite()
        showTools = false
        controlsVisible = false
        pausePlayback()
        withAnimation(.easeInOut(duration: 0.25)) {
            isExiting = true
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.27) {
            guard generation == exitGeneration else { return }
            nativeController.teardown()
            remuxStopNonce += 1
            // One runloop with the black cover still up so
            // teardown/criteria-restore starts before the
            // cover goes away, then dismiss unanimated.
            DispatchQueue.main.async {
                guard generation == exitGeneration else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { action() }
            }
        }
    }

    // MARK: Controls chrome (auto-hide / Menu)

    /// Show controls + time indicator and (re)start the hide timer.
    /// Called on entry, any remote press, and every control action.
    private func showControls() {
        guard !isExiting else { return }
        // One focus owner: chrome APPEARING releases the hidden
        // anchor / skip-button focus so the transport's
        // play/pause is the only highlighted control. (Only on
        // the hidden→visible transition: clearing while already
        // visible would drop focus with nowhere to land.)
        if !controlsVisible {
            hiddenAnchorFocused = false
            skipButtonFocused = false
            withAnimation(.easeOut(duration: 0.25)) {
                controlsVisible = true
            }
        }
        controlsHideTask?.cancel()
        controlsHideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, !showTools, !isPaused,
                  !bothEnginesFailed else { return }
            hideControls()
        }
    }

    private func hideControls() {
        controlsHideTask?.cancel()
        withAnimation(.easeOut(duration: 0.25)) {
            controlsVisible = false
            showTools = false
        }
        // Hand focus to exactly one invisible-or-skip owner so
        // the next press always lands somewhere predictable.
        if activeSkipSegment == nil {
            hiddenAnchorFocused = true
        } else {
            skipButtonFocused = true
        }
    }

    /// Native path has no host-visible video-format publisher, so
    /// the stats-overlay format label comes from the parsed
    /// stream title; the remux path reports the real presented
    /// format instead. (No Dolby/HDR badge is drawn over
    /// playback — format lives in the stats overlay only.)
    private static func nativeHDRHint(_ stream: AddonStream) -> String {
        let info = StreamParser.parse(stream)
        return info.hdr.isHDR ? info.hdr.label : ""
    }

    // MARK: Skip segments (المقدمة / الملخص / النهاية)

    private func skipEnabled(_ kind: SkipSegmentKind) -> Bool {
        switch kind {
        case .recap: return store.settings.skipRecapEnabled
        case .intro: return store.settings.skipIntroEnabled
        case .outro: return store.settings.skipOutroEnabled
        }
    }

    private func skipMode(_ kind: SkipSegmentKind) -> SkipSegmentMode {
        switch kind {
        case .recap: return store.settings.skipRecapMode
        case .intro: return store.settings.skipIntroMode
        case .outro: return store.settings.skipOutroMode
        }
    }

    /// Segments resolved for this playback, in priority order:
    /// chapters/metadata markers > learned per-show marks > defaults
    /// (recap button in the first ~90s, intro button early skipping
    /// ~85s, outro button in the last ~2 minutes).
    private var resolvedSkipSegments: [SkipSegment] {
        guard request.type == "series", !request.isTrailer,
              durationSeconds > 120 else { return [] }
        let marks = request.metaID.flatMap { store.skipMarks(showID: $0) }
        var segments: [SkipSegment] = []

        func chapter(_ kind: SkipSegmentKind) -> SkipSegment? {
            chapterSegments.first { $0.kind == kind }
        }

        // Defaults are guesses for a fresh start only: resuming
        // mid-episode must not offer تخطي المقدمة at minute 20.
        let freshStart = initialResumeSeconds < 180
        if skipEnabled(.recap) {
            if let segment = chapter(.recap) {
                segments.append(segment)
            } else if let end = marks?.recapEndSeconds,
                      end > 10, end < 300 {
                segments.append(SkipSegment(
                    kind: .recap, windowStart: 0, windowEnd: end - 3,
                    targetSeconds: end, source: .learned))
            } else if freshStart {
                segments.append(SkipSegment(
                    kind: .recap, windowStart: 0, windowEnd: 87,
                    targetSeconds: 90, source: .default))
            }
        }
        if skipEnabled(.intro) {
            if let segment = chapter(.intro) {
                segments.append(segment)
            } else if let end = marks?.introEndSeconds,
                      end > 10, end < 600 {
                // Window opens ~2 min before the learned end,
                // not at 0: an automatic intro skip must not
                // also swallow a recap that precedes it.
                segments.append(SkipSegment(
                    kind: .intro,
                    windowStart: max(0, end - 120),
                    windowEnd: end - 3,
                    targetSeconds: end, source: .learned))
            } else if freshStart {
                // Default: button early in the episode; pressing it
                // jumps a typical intro length (~85s) from wherever
                // the viewer is. Window/target fixed at resolution
                // time from the resume position so it stays stable.
                let base = max(initialResumeSeconds, 0)
                segments.append(SkipSegment(
                    kind: .intro, windowStart: 0,
                    windowEnd: min(base + 240, 360),
                    targetSeconds: base + 85, source: .default))
            }
        }
        if skipEnabled(.outro) {
            if let segment = chapter(.outro) {
                segments.append(segment)
            } else if let beforeEnd = marks?.outroStartBeforeEndSeconds,
                      beforeEnd > 15, beforeEnd < 600,
                      beforeEnd < durationSeconds / 3 {
                segments.append(SkipSegment(
                    kind: .outro,
                    windowStart: durationSeconds - beforeEnd,
                    windowEnd: durationSeconds - 12,
                    targetSeconds: durationSeconds - 5,
                    source: .learned))
            } else {
                segments.append(SkipSegment(
                    kind: .outro,
                    windowStart: durationSeconds - 120,
                    windowEnd: durationSeconds - 12,
                    targetSeconds: durationSeconds - 5,
                    source: .default))
            }
        }
        return segments
    }

    /// The segment whose window contains the playhead. Recap wins
    /// over intro when both windows overlap at the very start.
    private var activeSkipSegment: SkipSegment? {
        let order: [SkipSegmentKind] = [.recap, .intro, .outro]
        let segments = resolvedSkipSegments
        for kind in order {
            if let segment = segments.first(where: { $0.kind == kind }),
               currentSeconds >= segment.windowStart,
               currentSeconds < segment.windowEnd,
               segment.targetSeconds > currentSeconds + 3,
               !dismissedSegments.contains(kind),
               !autoSkippedSegments.contains(kind) {
                return segment
            }
        }
        return nil
    }

    @ViewBuilder
    private var skipSegmentOverlay: some View {
        if let segment = activeSkipSegment {
            let automatic = skipMode(segment.kind) == .automatic
                && !segment.isDefault
            if automatic {
                Color.clear
                    .onAppear { applySkip(segment, automatic: true) }
            } else {
                // Skip pill DIRECTLY above the control bar,
                // aligned to the bar's physical right edge (same
                // centred column as the bar), in both languages.
                // Primary skip is rightmost, then next-episode,
                // then dismiss. While the bar is hidden the pill
                // rests low in the corner and glides up over the
                // bar when any press brings the bar back.
                VStack {
                    Spacer()
                    HStack(alignment: .center, spacing: 12) {
                        Spacer()
                        Button {
                            dismissedSegments.insert(segment.kind)
                            showControls()
                        } label: {
                            Text(store.tr("إخفاء", "Dismiss"))
                                .font(.system(size: 22, weight: .medium))
                                .foregroundColor(.white.opacity(0.85))
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                                .frostedGlass(cornerRadius: 999)
                        }
                        .buttonStyle(SnowyGlassFocusButtonStyle(
                            cornerRadius: 999, scale: 1.06))
                        if segment.kind == .outro,
                           request.hasNextEpisode,
                           store.settings.showNextEpisode,
                           onNextEpisode != nil {
                            // Next episode: deliberately small,
                            // beside تخطي النهاية, not the hero.
                            Button {
                                applySkip(segment, automatic: false,
                                          forceNextEpisode: true)
                            } label: {
                                Label(store.tr("الحلقة التالية",
                                               "Next Episode"),
                                      systemImage: "forward.end.fill")
                                    .font(.system(size: 22,
                                                  weight: .semibold))
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 10)
                                    .frostedGlass(cornerRadius: 999)
                                    .foregroundColor(.white)
                            }
                            .buttonStyle(SnowyGlassFocusButtonStyle(
                                cornerRadius: 999, scale: 1.06))
                        }
                        Button {
                            applySkip(segment, automatic: false)
                        } label: {
                            Label(skipTitle(segment.kind),
                                  systemImage: "forward.end.fill")
                                .font(.system(size: 22, weight: .semibold))
                                .padding(.horizontal, 22)
                                .padding(.vertical, 10)
                                .frostedGlass(cornerRadius: 999)
                                .foregroundColor(.white)
                        }
                        .buttonStyle(SnowyGlassFocusButtonStyle(
                            cornerRadius: 999, scale: 1.06))
                        .focused($skipButtonFocused)
                    }
                    .frame(maxWidth: PlayerChromeLayout.barMaxWidth)
                }
                .frame(maxWidth: .infinity)
                .environment(\.layoutDirection, .leftToRight)
                .padding(.horizontal, 60)
                .padding(.bottom, controlsVisible
                         ? PlayerChromeLayout.skipBottomPaddingVisible
                         : PlayerChromeLayout.skipBottomPaddingHidden)
                .animation(.easeOut(duration: 0.25),
                           value: controlsVisible)
            }
        }
    }

    private func skipTitle(_ kind: SkipSegmentKind) -> String {
        switch kind {
        case .recap:
            return store.tr("تخطي الملخص", "Skip Recap")
        case .intro:
            return store.tr("تخطي المقدمة", "Skip Intro")
        case .outro:
            return store.tr("تخطي النهاية", "Skip Outro")
        }
    }

    private func applySkip(_ segment: SkipSegment, automatic: Bool,
                           forceNextEpisode: Bool = false) {
        // Outro -> next episode exits smoothly (fade +
        // teardown); showing the chrome first would flash it
        // over the fade, so only manual in-episode skips do.
        let exitsToNext = segment.kind == .outro
            && (automatic || forceNextEpisode)
            && request.hasNextEpisode
            && store.settings.showNextEpisode
            && onNextEpisode != nil
        if !exitsToNext { showControls() }
        if automatic {
            guard !autoSkippedSegments.contains(segment.kind)
            else { return }
            autoSkippedSegments.insert(segment.kind)
        }
        // Outro: automatic mode (or the small الحلقة التالية
        // button) jumps to the next episode; the manual
        // تخطي النهاية button itself just skips the credits.
        if segment.kind == .outro, automatic || forceNextEpisode,
           request.hasNextEpisode,
           store.settings.showNextEpisode,
           let onNextEpisode {
            if !automatic { learnSkip(segment) }
            exitPlayer(onNextEpisode)
            return
        }
        if !automatic { learnSkip(segment) }
        seekPlayback(to: segment.targetSeconds)
    }

    /// Only chapter timings teach the per-show marks. Learning
    /// from a default guess (90 s recap, resume+85 s intro,
    /// 120 s outro) or re-learning a learned mark poisons the
    /// marks with our own assumptions and inflates their
    /// sample counts until auto-skip trusts a fiction.
    private func learnSkip(_ segment: SkipSegment) {
        guard segment.source == .chapter,
              segment.windowStart.isFinite,
              segment.targetSeconds.isFinite,
              segment.targetSeconds > segment.windowStart,
              durationSeconds <= 0
                || segment.targetSeconds <= durationSeconds,
              let showID = request.metaID else { return }
        switch segment.kind {
        case .recap:
            guard segment.targetSeconds > 10,
                  segment.targetSeconds < 300 else { return }
            store.learnRecapEnd(showID: showID,
                                landedSeconds: segment.targetSeconds)
        case .intro:
            guard segment.targetSeconds > 10,
                  segment.targetSeconds < 600 else { return }
            store.learnIntroEnd(showID: showID,
                                landedSeconds: segment.targetSeconds)
        case .outro:
            // Credits start at the chapter start, not wherever
            // in the window the button happened to be pressed
            // (pressing late used to shrink the mark).
            let beforeEnd = durationSeconds - segment.windowStart
            guard beforeEnd > 15, beforeEnd < 600,
                  durationSeconds <= 0
                    || beforeEnd < durationSeconds / 3
            else { return }
            store.learnOutroStart(
                showID: showID, secondsBeforeEnd: beforeEnd)
        }
    }

    private func seekPlayback(by delta: Double) {
        guard delta.isFinite else { return }
        // Rapid presses accumulate from the pending target,
        // not the stale playhead (native seeks are async).
        let base = pendingSeekTarget != nil
            && Date().timeIntervalSince(pendingSeekAt) < 2
            ? pendingSeekTarget! : currentSeconds
        seekPlayback(to: base + delta)
    }

    private func seekPlayback(to seconds: Double) {
        guard seconds.isFinite else { return }
        let upper = durationSeconds > 1
            ? durationSeconds - 1 : max(seconds, 0)
        let target = wamdaClamped(seconds, 0, upper)
        pendingSeekTarget = target
        pendingSeekAt = Date()
        switch engine {
        case .native:
            nativeController.seek(to: target)
        case .remux:
            remuxSeekTarget = target
            remuxSeekNonce += 1
        }
    }

    /// Chapter/metadata markers, when the stream exposes them.
    /// AVFoundation reads chapters from MP4/MOV/HLS; MKV remux
    /// chapters are not exposed to the host by AetherEngine, so
    /// those fall through to learned marks / defaults honestly.
    private func loadChapterSegments() async {
        let generation = playbackGeneration
        // Only the native engine's containers: an AVURLAsset
        // probe of an MKV remux opens a competing connection
        // against playback bandwidth and finds no chapters.
        guard request.type == "series", !request.isTrailer,
              engine == .native,
              let urlString = request.stream.url,
              let url = URL(string: urlString),
              ["mp4", "mov", "m4v", "m3u8"].contains(
                  url.pathExtension.lowercased())
        else { return }
        let headers = request.stream.requestHeaders
        let asset = headers.isEmpty
            ? AVURLAsset(url: url)
            : AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": headers])
        guard let groups = try? await asset
            .loadChapterMetadataGroups(
                bestMatchingPreferredLanguages: ["ar", "en"]),
              groups.count > 1 else { return }
        var parsed: [(start: Double, title: String)] = []
        for group in groups {
            let start = CMTimeGetSeconds(group.timeRange.start)
            guard start.isFinite, start >= 0 else { continue }
            var title = ""
            for item in group.items
            where item.commonKey == .commonKeyTitle {
                if let value = try? await item.load(.stringValue) {
                    title = value ?? ""
                }
            }
            parsed.append((start, title.lowercased()))
        }
        parsed.sort { $0.start < $1.start }
        var segments: [SkipSegment] = []
        for (index, chapter) in parsed.enumerated() {
            let end = index + 1 < parsed.count
                ? parsed[index + 1].start
                : (durationSeconds > 0 ? durationSeconds
                                       : chapter.start + 120)
            guard end.isFinite, end - chapter.start > 8,
                  chapter.start < 12 * 3600 else { continue }
            let title = chapter.title
            let kind: SkipSegmentKind?
            if title.contains("recap") || title.contains("previously")
                || title.contains("ملخص") || title.contains("سابق") {
                kind = .recap
            } else if title.contains("intro")
                || title.contains("opening")
                || title.contains("مقدمة") || title.contains("شارة") {
                kind = .intro
            } else if title.contains("credit")
                || title.contains("outro") || title.contains("ending")
                || title.contains("نهاية") || title.contains("ختام") {
                kind = .outro
            } else {
                kind = nil
            }
            if let kind, !segments.contains(where: { $0.kind == kind }) {
                segments.append(SkipSegment(
                    kind: kind, windowStart: chapter.start,
                    windowEnd: end - 3, targetSeconds: end,
                    source: .chapter))
            }
        }
        guard !Task.isCancelled,
              generation == playbackGeneration else { return }
        // Sanitize: window must be non-empty and inside duration.
        let clean = segments.filter {
            $0.windowEnd > $0.windowStart
                && $0.targetSeconds > $0.windowStart
                && (durationSeconds <= 0
                    || $0.targetSeconds <= durationSeconds + 5)
        }
        if !clean.isEmpty { chapterSegments = clean }
    }


    // MARK: Subtitle sync (مزامنة الترجمة)
    //
    // Honest scope: sync = select the preferred-language subtitle
    // (chosen file first, else embedded/external), apply the saved
    // per-title/global offset, and verify the file loads AND the
    // engine actually made that track active. It is NOT
    // audio-based auto-alignment, and success is never claimed
    // for a wrong-language fallback track.

    private var preferredExternalSubtitle: AddonSubtitle? {
        if let chosenSubtitleURL,
           let chosen = request.subtitles.first(
               where: { $0.url == chosenSubtitleURL }) {
            return chosen
        }
        // Preferred language only — no "first file whatever its
        // language" fallback dressed up as a successful sync.
        let language = store.settings.preferredSubtitleLanguage
        return request.subtitles.first {
            wamdaLanguageMatches($0.lang, preferred: language)
        }
    }

    /// Verify an external subtitle file actually loads (range sample;
    /// some servers reject HEAD, so a small ranged GET is used).
    private func verifySubtitleFile(_ subtitle: AddonSubtitle) async -> Bool {
        guard let url = URL(string: subtitle.url) else { return false }
        var probe = URLRequest(url: url)
        probe.setValue("bytes=0-4095", forHTTPHeaderField: "Range")
        probe.timeoutInterval = 10
        guard !Task.isCancelled,
              let (data, response) = try? await URLSession.shared
                .data(for: probe),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              !data.isEmpty else { return false }
        return true
    }

    /// Single managed sync task: a new request cancels the old,
    /// and fallback/exit/disappear cancel it (generation guard
    /// inside syncSubtitles covers tasks already past cancel).
    private func startSubtitleSync(
        explicitEmbeddedLabel: String? = nil
    ) {
        subtitleSyncTask?.cancel()
        let generation = playbackGeneration
        subtitleSyncTask = Task {
            await syncSubtitles(
                explicitEmbeddedLabel: explicitEmbeddedLabel,
                generation: generation)
        }
    }

    /// Automatic subtitle synchronization on playback start, and
    /// manual re-sync from the player subtitle menu. Shows the
    /// تمت/فشلت مزامنة الترجمة toast either way.
    private func syncSubtitles(
        explicitEmbeddedLabel: String? = nil,
        generation: Int? = nil
    ) async {
        let generation = generation ?? playbackGeneration
        guard !request.isTrailer, !Task.isCancelled,
              generation == playbackGeneration else { return }
        // Saved offset is already loaded into subtitleOffsetMs and
        // applied by the remux overlay; re-assert persistence so the
        // synced state (track + offset) is what gets remembered.
        persistOffsets()
        let language = store.settings.preferredSubtitleLanguage
        var success = false

        switch engine {
        case .remux:
            if let explicitEmbeddedLabel {
                subtitleSelectionName = explicitEmbeddedLabel
                subtitleSelectionNonce += 1
                success = await waitForActiveSubtitle(
                    matching: explicitEmbeddedLabel)
            } else if let external = preferredExternalSubtitle {
                subtitleSelectionName = external.trackName
                subtitleSelectionNonce += 1
                // Both halves required: the file loads AND the
                // engine made exactly that track active.
                let fileOK = await verifySubtitleFile(external)
                let activeOK = await waitForActiveSubtitle(
                    matching: external.trackName)
                success = fileOK && activeOK
            } else {
                // Embedded only: wait briefly for the track
                // list, pick a preferred-language track, and
                // confirm it became active. An active track in
                // some other language is not a success.
                for _ in 0..<10 where embeddedSubtitleLabels.isEmpty {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                if let activeSubtitleLabel,
                   wamdaLanguageMatches(activeSubtitleLabel,
                                        preferred: language) {
                    success = true
                } else if let label = embeddedSubtitleLabels
                    .first(where: {
                        wamdaLanguageMatches($0,
                                             preferred: language)
                    }) {
                    subtitleSelectionName = label
                    subtitleSelectionNonce += 1
                    success = await waitForActiveSubtitle(
                        matching: label)
                }
            }
        case .native:
            // External files cannot attach on the native path
            // (the tools panel says so); sync selects/verifies
            // the embedded legible track in the preferred
            // language instead, and only claims success for
            // that track actually being selected.
            success = await nativeController
                .syncEmbeddedSubtitles(
                    preferredLanguage: language,
                    label: explicitEmbeddedLabel)
            embeddedSubtitleLabels = await nativeController
                .embeddedSubtitleLabels()
        }
        guard !Task.isCancelled,
              generation == playbackGeneration, !isExiting
        else { return }
        showSubtitleToast(success: success)
    }

    /// Poll (up to ~3 s) for the remux engine to report the
    /// wanted track as active. Track labels are
    /// "name · language · codec", so containment is the match.
    private func waitForActiveSubtitle(
        matching wanted: String
    ) async -> Bool {
        for _ in 0..<12 {
            if Task.isCancelled { return false }
            if let activeSubtitleLabel,
               activeSubtitleLabel == wanted
                || activeSubtitleLabel
                    .components(separatedBy: " · ")
                    .first == wanted {
                return true
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return false
    }

    private func showSubtitleToast(success: Bool) {
        subtitleToastTask?.cancel()
        withAnimation { subtitleToast = success }
        subtitleToastTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation { subtitleToast = nil }
        }
    }

    @ViewBuilder
    private var subtitleSyncToast: some View {
        if let subtitleToast {
            VStack {
                Label(
                    subtitleToast
                        ? store.tr("تم اختيار الترجمة والتحقق منها",
                                   "Subtitle selected and verified")
                        : store.tr("تعذّر التحقق من الترجمة المختارة",
                                   "Could not verify the selected subtitle"),
                    systemImage: subtitleToast
                        ? "checkmark.circle.fill"
                        : "exclamationmark.circle.fill")
                    .font(.system(size: 27, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 30)
                    .padding(.vertical, 14)
                    .frostedGlass(cornerRadius: 16)
                Spacer()
            }
            .padding(.top, 60)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    /// Player subtitle menu rows: اختيار ملف الترجمة (external files
    /// + embedded tracks) and manual إعادة مزامنة الترجمة.
    private var subtitleMenuRows: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 18) {
                Text(store.tr("اختيار ملف الترجمة",
                              "Choose Subtitle File"))
                    .frame(width: 260, alignment: .leading)
                Menu {
                    Button {
                        chosenSubtitleURL = nil
                        subtitleSelectionName = nil
                        if let metaID = request.metaID {
                            store.rememberSubtitleChoice(
                                metaID: metaID, subtitle: nil)
                        }
                        startSubtitleSync()
                    } label: {
                        Label(store.tr("تلقائي (اللغة المفضلة)",
                                       "Automatic (preferred)"),
                              systemImage: chosenSubtitleURL == nil
                                  ? "checkmark.circle.fill" : "circle")
                    }
                    ForEach(request.subtitles, id: \.url) { subtitle in
                        Button {
                            chooseSubtitleFile(subtitle)
                        } label: {
                            Label(subtitle.pickerLabel,
                                  systemImage:
                                    chosenSubtitleURL == subtitle.url
                                        ? "checkmark.circle.fill"
                                        : "captions.bubble")
                        }
                    }
                    if !embeddedSubtitleLabels.isEmpty {
                        Section(store.tr("مسارات مدمجة",
                                         "Embedded tracks")) {
                            ForEach(embeddedSubtitleLabels,
                                    id: \.self) { label in
                                Button {
                                    chooseEmbeddedSubtitle(label)
                                } label: {
                                    Label(label,
                                          systemImage:
                                            activeSubtitleLabel == label
                                                ? "checkmark.circle.fill"
                                                : "captions.bubble")
                                }
                            }
                        }
                    }
                } label: {
                    Label(chosenSubtitleMenuLabel,
                          systemImage: "captions.bubble.fill")
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(
                    cornerRadius: 12, scale: 1.05))
                Button {
                    startSubtitleSync()
                } label: {
                    Label(store.tr("إعادة اختيار الترجمة والتحقق",
                                   "Re-select & Verify Subtitles"),
                          systemImage: "arrow.triangle.2.circlepath")
                }
                .foregroundColor(Color.white)
            }
            Text(store.tr(
                "المزامنة تختار ترجمة اللغة المفضلة وتطبق الإزاحة المحفوظة وتتحقق إن الملف تحمّل وصار هو المسار النشط — مو محاذاة صوتية تلقائية.",
                "Sync selects the preferred-language subtitle, applies your saved offset, and verifies the file loads and became the active track — not audio-based auto-alignment."))
                .font(.system(size: 23))
                .foregroundColor(.white.opacity(0.7))
        }
    }

    private var chosenSubtitleMenuLabel: String {
        if let chosenSubtitleURL,
           let chosen = request.subtitles.first(
               where: { $0.url == chosenSubtitleURL }) {
            return chosen.pickerLabel
        }
        return activeSubtitleLabel
            ?? store.tr("تلقائي", "Automatic")
    }

    private func chooseSubtitleFile(_ subtitle: AddonSubtitle) {
        chosenSubtitleURL = subtitle.url
        subtitleSelectionName = subtitle.trackName
        subtitleSelectionNonce += 1
        if let metaID = request.metaID {
            store.rememberSubtitleChoice(metaID: metaID,
                                         subtitle: subtitle)
        }
        startSubtitleSync()
    }

    private func chooseEmbeddedSubtitle(_ label: String) {
        chosenSubtitleURL = nil
        // Verified through syncSubtitles (engine must report
        // the track active) — no instant success toast.
        startSubtitleSync(explicitEmbeddedLabel: label)
    }

    private func pausePlayback() {
        nativeController.pause()
        pauseCommand += 1
    }

    private func recordProgress(currentTime: Double,
                                duration: Double,
                                from source: PlayerEngineKind) {
        // Stale ticks from an engine we already fell back from
        // must not move the playhead/resume or clear banners.
        guard source == engine, !isExiting,
              duration.isFinite, duration > 0,
              currentTime.isFinite, currentTime >= 0
        else { return }
        let currentTime = min(currentTime, duration)
        if !currentEngineProgressed {
            currentEngineProgressed = true
            // Fallback engine is playing: the "trying…" banner
            // has done its job.
            if failureMessage != nil { clearFailureMessage() }
        }
        if !subtitleSyncAttempted, !request.isTrailer {
            subtitleSyncAttempted = true
            startSubtitleSync()
        }
        currentSeconds = currentTime
        durationSeconds = duration
        lastProgressAt = Date()
        if isPaused { isPaused = false }
        if request.isTrailer {
            // Keep resume/sleep bookkeeping, record nothing.
            resumeSeconds = currentTime
            lastFraction = currentTime / duration
            return
        }
        if let lastProgressTime {
            let delta = currentTime - lastProgressTime
            if delta > 0, delta < 5 { watchedSeconds += delta }
        }
        lastProgressTime = currentTime
        // End handling once: sleep-at-end pauses at the end
        // (not 8 s early); watched/progress settle below.
        if duration - currentTime <= 1, !didHandleEnd {
            didHandleEnd = true
            if sleepOption == .endOfEpisode {
                sleepOption = .off
                sleepDeadline = nil
                pausePlayback()
            }
            isPaused = true
        } else if duration - currentTime > 30 {
            didHandleEnd = false
        }
        let fraction = wamdaClamped(currentTime / duration, 0, 1)
        lastFraction = fraction
        // Throttle store writes: progress ticks every second,
        // persistence needs ~10 s (flush on exit/fallback).
        let writeDue = Date().timeIntervalSince(
                lastProgressWriteAt) >= 10
            || abs(fraction - lastWrittenFraction) >= 0.02
        if fraction >= 0.95 {
            // Completed: clear the stored resume point instead
            // of saving ~0.97, which reopened the title on its
            // credits and instantly re-completed it. Seeking
            // back below the threshold resumes normal saving.
            resumeSeconds = 0
            if writeDue || !didMarkWatched {
                lastProgressWriteAt = Date()
                lastWrittenFraction = fraction
                store.setProgress(
                    videoID: request.videoID, fraction: 0,
                    metaID: request.metaID, type: request.type,
                    name: request.title, poster: request.poster)
            }
            if !didMarkWatched {
                didMarkWatched = true
                store.setWatched(
                    videoID: request.videoID, watched: true,
                    metaID: request.metaID, type: request.type)
            }
        } else {
            resumeSeconds = currentTime
            if fraction < 0.9 { didMarkWatched = false }
            if writeDue {
                lastProgressWriteAt = Date()
                lastWrittenFraction = fraction
                store.setProgress(
                    videoID: request.videoID, fraction: fraction,
                    metaID: request.metaID, type: request.type,
                    name: request.title, poster: request.poster)
            }
        }
        // Trakt scrobbling, throttled: start once, then a pause
        // checkpoint at most every 60 s while playing. Exit sends the
        // final pause/stop (see onDisappear). Never per-second spam.
        if store.isGuestMode {
            // Guest: local resume only, no Trakt scrobble.
        } else if !scrobbleStarted, fraction > 0,
                  traktIdentity != nil {
            scrobbleStarted = true
            lastScrobbleCheckpoint = Date()
            store.trakt.scrobble(.start, identity: traktIdentity,
                                 progressPercent: fraction * 100)
        } else if scrobbleStarted,
                  Date().timeIntervalSince(lastScrobbleCheckpoint) >= 60 {
            lastScrobbleCheckpoint = Date()
            store.trakt.scrobble(.pause, identity: traktIdentity,
                                 progressPercent: fraction * 100)
        }
    }

    /// Item 18: pause emblem — a yellow play triangle centred
    /// in a clear arched doorway opening with golden light
    /// inside, on a black background. Title + remaining /
    /// ends-at sit under the emblem in a frosted capsule.
    /// Non-interactive: chrome drawn above it stays focusable.
    private var pauseEmblem: some View {
        let remaining = max(durationSeconds - currentSeconds, 0)
        let finish = Date().addingTimeInterval(
            remaining / max(speed, 0.1))
        return ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 34) {
                PauseDoorwayEmblem()
                    .frame(width: 340, height: 440)
                VStack(spacing: 8) {
                    Text(request.title)
                        .font(.system(size: 34, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(store.tr(
                        "المتبقي \(Self.clockText(remaining)) — ينتهي الساعة \(Self.timeText(finish))",
                        "\(Self.clockText(remaining)) left — finishes at \(Self.timeText(finish))"))
                        .font(.system(size: 24, weight: .medium))
                        .foregroundColor(.white.opacity(0.85))
                }
                .padding(.horizontal, 36)
                .padding(.vertical, 18)
                .frostedGlass(cornerRadius: 999)
            }
            .padding(.horizontal, 90)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    /// Remaining-time indicator: TRAILING bottom corner
    /// (physical left in Arabic), opposite the skip pill
    /// (item 9), frosted snowy glass. Updates on seek/speed
    /// because it derives from live progress + speed.
    private var finishTimeBadge: some View {
        let remaining = max(durationSeconds - currentSeconds, 0)
        let finish = Date().addingTimeInterval(
            remaining / max(speed, 0.1))
        return VStack {
            Spacer()
            HStack {
                Spacer()
                Text(store.tr(
                    "المتبقي \(Self.clockText(remaining)) • ينتهي الساعة \(Self.timeText(finish))",
                    "\(Self.clockText(remaining)) left • Ends at \(Self.timeText(finish))"))
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .frostedGlass(cornerRadius: 14)
            }
        }
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
        .padding(.horizontal, 90)
        .padding(.bottom, 250)
        .allowsHitTesting(false)
        .opacity(store.cinemaModeActive ? 0.35 : 1)
    }

    private static func clockText(_ seconds: Double) -> String {
        let total = Int(wamdaClamped(seconds, 0, 12 * 3600))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d",
                          total / 3600, (total % 3600) / 60,
                          total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    // MARK: Player extras UI (speed / sleep / offsets / stats)

    private var toolsOverlay: some View {
        VStack(alignment: .trailing, spacing: 16) {
            HStack(spacing: 18) {
                // Native (AVKit) path has no custom transport
                // bar, so episode controls live here in the
                // chrome; the remux bar carries its own. RTL:
                // previous episode is first (physical right in
                // Arabic), tools at the trailing edge.
                if engine == .native, request.type == "series" {
                    episodeChromeButton(
                        title: store.tr("الحلقة السابقة",
                                        "Previous Episode"),
                        symbol: "backward.end.fill",
                        enabled: onPreviousEpisode != nil) {
                        if let onPreviousEpisode {
                            exitPlayer(onPreviousEpisode)
                        }
                    }
                    episodeChromeButton(
                        title: store.tr("الحلقة التالية",
                                        "Next Episode"),
                        symbol: "forward.end.fill",
                        enabled: onNextEpisode != nil) {
                        if let onNextEpisode {
                            exitPlayer(onNextEpisode)
                        }
                    }
                }
                Spacer()
                Button {
                    showTools.toggle()
                    // Open panel pins the chrome; closing restarts
                    // the auto-hide timer.
                    if showTools {
                        controlsHideTask?.cancel()
                    } else {
                        showControls()
                    }
                } label: {
                    Label(store.tr("أدوات المشغّل", "Player Tools"),
                          systemImage: "slider.horizontal.3")
                        .font(.system(size: 27, weight: .semibold))
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                        .frostedGlass(cornerRadius: 14)
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(
                    cornerRadius: 14, scale: 1.06))
                .foregroundColor(.white)
                .opacity(store.cinemaModeActive && !showTools
                         ? 0.25 : 1)
            }
            if showTools {
                toolsPanel
            }
            Spacer()
        }
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
        .padding(.horizontal, 90)
        .padding(.top, 130)
    }

    private func episodeChromeButton(
        title: String, symbol: String, enabled: Bool,
        action: @escaping () -> Void) -> some View {
        Button {
            showControls()
            action()
        } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 25, weight: .semibold))
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frostedGlass(cornerRadius: 14)
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(
            cornerRadius: 14, scale: 1.06))
        .foregroundColor(.white)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(title)
    }

    private var toolsPanel: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 18) {
                Text(store.tr("السرعة", "Speed"))
                    .frame(width: 260, alignment: .leading)
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0],
                        id: \.self) { value in
                    Button((speed == value ? "✓ " : "")
                           + String(format: "%.2gx", value)) {
                        speed = wamdaClamped(value, 0.5, 2,
                                             fallback: 1)
                        nativeController.setRate(speed)
                    }
                    .foregroundColor(.white)
                }
            }
            HStack(spacing: 18) {
                Text(store.tr("مؤقت النوم", "Sleep Timer"))
                    .frame(width: 260, alignment: .leading)
                Button(sleepLabel) {
                    sleepOption = sleepOption.next
                    if case .minutes(let minutes) = sleepOption {
                        sleepDeadline = Date().addingTimeInterval(
                            Double(minutes) * 60)
                    } else {
                        sleepDeadline = nil
                    }
                }
                .foregroundColor(Color.white)
                if let sleepDeadline {
                    Text(store.tr(
                        "يوقف بعد \(max(0, Int(sleepDeadline.timeIntervalSinceNow / 60))) دقيقة",
                        "Pauses in \(max(0, Int(sleepDeadline.timeIntervalSinceNow / 60))) min"))
                        .foregroundColor(.white.opacity(0.75))
                }
            }
            offsetRow(
                title: store.tr("إزاحة الترجمة", "Subtitle Offset"),
                valueMs: subtitleOffsetMs) { delta in
                    subtitleOffsetMs = min(max(subtitleOffsetMs + delta,
                                               -5000), 5000)
                    persistOffsets()
                }
            subtitleMenuRows
            offsetRow(
                title: store.tr("إزاحة الصوت", "Audio Offset"),
                valueMs: audioOffsetMs) { delta in
                    audioOffsetMs = min(max(audioOffsetMs + delta,
                                            -5000), 5000)
                    persistOffsets()
                }
            HStack(spacing: 18) {
                Text(store.tr("وضع السينما", "Cinema Mode"))
                    .frame(width: 260, alignment: .leading)
                Button(store.cinemaModeActive
                       ? store.tr("مفعّل — إيقاف", "On — Turn Off")
                       : store.tr("تفعيل", "Turn On")) {
                    store.cinemaModeActive.toggle()
                    if store.cinemaModeActive { showStats = false }
                }
                .foregroundColor(Color.white)
                Text(store.tr(
                    "بافر عميق، بدون ساعة/إحصائيات، واجهة خافتة — ويرجع كل شي بعد الخروج",
                    "Deep buffer, no clock/stats, dimmed chrome — restored after"))
                    .font(.system(size: 23))
                    .foregroundColor(.white.opacity(0.7))
            }
            HStack(spacing: 18) {
                Text(store.tr("إحصائيات التشغيل", "Playback Stats"))
                    .frame(width: 260, alignment: .leading)
                Button(showStats
                       ? store.tr("إخفاء", "Hide")
                       : store.tr("إظهار", "Show")) {
                    showStats.toggle()
                }
                .foregroundColor(Color.white)
            }
            if engine == .native {
                Text(store.tr(
                    "ملاحظة: ملفات الترجمة الخارجية وإزاحة الصوت/الترجمة غير متاحة في مشغّل Apple السريع — تشتغل في مشغّل الريمكس، وهنا تُختار الترجمة المدمجة. السرعة ومؤقت النوم يشتغلان في الاثنين.",
                    "Note: external subtitle files and audio/subtitle offsets are unavailable in the fast Apple player — they work in the remux player; here the embedded subtitle is selected. Speed and sleep timer work in both."))
                    .font(.system(size: 23))
                    .foregroundColor(.white.opacity(0.75))
                    .frame(maxWidth: 1050, alignment: .leading)
            }
        }
        .font(.system(size: 27))
        .foregroundColor(.white)
        .padding(30)
        .frostedGlass(cornerRadius: 22)
        // Items 5/8: the single snowy-glass focus ring for
        // every button in the panel; labels draw none.
        .buttonStyle(SnowyGlassFocusButtonStyle(
            cornerRadius: 12, scale: 1.06))
    }

    private var sleepLabel: String {
        switch sleepOption {
        case .off: return store.tr("مغلق", "Off")
        case .minutes(let minutes):
            return store.tr("\(minutes) دقيقة", "\(minutes) min")
        case .endOfEpisode:
            return store.tr("نهاية الحلقة", "End of episode")
        }
    }

    private func offsetRow(title: String, valueMs: Int,
                           adjust: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 16) {
            Text(title).frame(width: 260, alignment: .leading)
            Button("-500") { adjust(-500) }
            Button("-50") { adjust(-50) }
            Text(String(format: "%+d ms", valueMs))
                .font(.system(size: 27, design: .monospaced))
                .foregroundColor(Color.white)
                .frame(width: 170)
            Button("+50") { adjust(50) }
            Button("+500") { adjust(500) }
            Button(store.tr("تصفير", "Reset")) { adjust(-valueMs) }
        }
    }

    private func persistOffsets() {
        store.setOffsets(videoID: request.videoID,
                         subtitleMs: subtitleOffsetMs,
                         audioMs: audioOffsetMs)
    }

    private var statsOverlay: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(store.tr("إحصائيات التشغيل", "Playback Stats"))
                .font(.system(size: 27, weight: .bold))
                .foregroundColor(Color.white)
            if let bitrate = stats.bitrateMbps,
               bitrate.isFinite, bitrate > 0 {
                statLine(store.tr("معدل البت", "Bitrate"),
                         String(format: "%.1f Mbps%@", bitrate,
                                stats.bitrateIsEstimate
                                    ? store.tr(" (تقديري)", " (est.)")
                                    : ""))
            }
            if !stats.resolutionLabel.isEmpty {
                statLine(store.tr("الدقة", "Resolution"),
                         stats.resolutionLabel)
            }
            if !stats.codecLabel.isEmpty {
                statLine(store.tr("الترميز", "Codec"), stats.codecLabel)
            }
            if !stats.hdrLabel.isEmpty {
                statLine("HDR", stats.hdrLabel)
            }
            if !stats.dvDetailLabel.isEmpty {
                statLine("Dolby Vision", stats.dvDetailLabel)
            }
            if let buffer = stats.bufferSeconds,
               buffer.isFinite, buffer >= 0 {
                statLine(store.tr("البافر", "Buffer"),
                         String(format: "%.0f s", buffer))
            }
            statLine(store.tr("إطارات ساقطة", "Dropped Frames"),
                     stats.droppedFrames.map(String.init) ?? "—")
            statLine(store.tr("المشغّل", "Engine"),
                     engine == .remux
                        ? store.tr("الريمكس", "Remux")
                        : store.tr("السريع", "Fast"))
            Spacer()
        }
        .padding(24)
        .frostedGlass(cornerRadius: 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 90)
        .padding(.top, 130)
        .allowsHitTesting(false)
    }

    private func statLine(_ title: String, _ value: String) -> some View {
        HStack(spacing: 14) {
            Text(title)
                .foregroundColor(.white.opacity(0.7))
                .frame(width: 220, alignment: .leading)
            Text(value).foregroundColor(.white)
        }
        .font(.system(size: 24, design: .monospaced))
    }


    private var unplayableView: some View {
        VStack(spacing: 24) {
            Image(systemName: "play.slash")
                .font(.system(size: 64))
            Text(store.tr("هذا الرابط غير قابل للتشغيل مباشرة",
                          "This stream has no direct playable URL"))
                .font(.system(size: 34, weight: .semibold))
                .multilineTextAlignment(.center)
            Button(store.tr("رجوع", "Back")) { dismiss() }
                .font(.system(size: 28, weight: .semibold))
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 16, scale: 1.06))
        }
        .foregroundColor(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Pause emblem (item 18)

/// Arched doorway, doors open, golden light spilling out, with
/// a yellow play triangle in the centre of the opening.
struct PauseDoorwayEmblem: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                // Golden light inside the opening.
                ArchShape()
                    .fill(LinearGradient(
                        colors: [Color(red: 1.0, green: 0.92,
                                       blue: 0.55),
                                 Color(red: 1.0, green: 0.72,
                                       blue: 0.18),
                                 Color(red: 0.85, green: 0.48,
                                       blue: 0.05)],
                        startPoint: .top, endPoint: .bottom))
                // Bright core of the light.
                ArchShape()
                    .fill(RadialGradient(
                        colors: [Color.white.opacity(0.85),
                                 Color.clear],
                        center: .center,
                        startRadius: 10,
                        endRadius: w * 0.62))
                    .padding(.horizontal, w * 0.10)
                    .padding(.top, h * 0.06)
                // Open door panels, angled inward.
                DoorPanelShape(mirrored: false)
                    .fill(Color.black.opacity(0.62))
                DoorPanelShape(mirrored: true)
                    .fill(Color.black.opacity(0.62))
                DoorPanelShape(mirrored: false)
                    .stroke(Color(red: 1.0, green: 0.78,
                                  blue: 0.25).opacity(0.9),
                            lineWidth: 3)
                DoorPanelShape(mirrored: true)
                    .stroke(Color(red: 1.0, green: 0.78,
                                  blue: 0.25).opacity(0.9),
                            lineWidth: 3)
                // Clear arched frame.
                ArchShape()
                    .stroke(LinearGradient(
                        colors: [Color(red: 1.0, green: 0.85,
                                       blue: 0.35),
                                 Color(red: 0.80, green: 0.52,
                                       blue: 0.08)],
                        startPoint: .top, endPoint: .bottom),
                            lineWidth: 7)
                // Threshold step the light falls on.
                Capsule()
                    .fill(Color(red: 1.0, green: 0.75,
                                blue: 0.22).opacity(0.55))
                    .frame(width: w * 0.86, height: 10)
                    .offset(y: h * 0.50)
                    .blur(radius: 4)
                // Yellow play triangle, centred in the opening.
                PlayTriangleShape()
                    .fill(Color(red: 1.0, green: 0.82, blue: 0.10))
                    .overlay(PlayTriangleShape().stroke(
                        Color.black.opacity(0.35), lineWidth: 3))
                    .frame(width: w * 0.34, height: w * 0.38)
                    .offset(x: w * 0.03, y: h * 0.04)
                    .shadow(color: Color(red: 1.0, green: 0.75,
                                         blue: 0.15).opacity(0.8),
                            radius: 22)
            }
        }
        .accessibilityLabel("Paused")
    }
}

/// Rectangle with a semicircular arch top.
struct ArchShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius = rect.width / 2
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX,
                                 y: rect.minY + radius))
        path.addArc(center: CGPoint(x: rect.midX,
                                    y: rect.minY + radius),
                    radius: radius,
                    startAngle: .degrees(180),
                    endAngle: .degrees(0),
                    clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// One open door leaf, foreshortened toward the centre.
struct DoorPanelShape: Shape {
    var mirrored: Bool
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: mirrored ? rect.maxX - x * w
                                : rect.minX + x * w,
                    y: rect.minY + y * h)
        }
        var path = Path()
        path.move(to: point(0.03, 0.99))
        path.addLine(to: point(0.30, 0.90))
        path.addLine(to: point(0.30, 0.34))
        path.addLine(to: point(0.03, 0.46))
        path.closeSubpath()
        return path
    }
}

struct PlayTriangleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Native engine (AVPlayer)

/// AVPlayerViewController wrapper. Custom HTTP headers from the add-on's
/// behaviorHints are passed via AVURLAsset options. Reports load failure
/// (item status .failed) so PlayerView can fall back to the remux engine.
/// Control channel for the native engine (speed / sleep pause).
/// Note: AVPlayer offers no audio-delay or embedded-subtitle offset
/// API — those extras apply to the remux engine only (UI says so).
final class NativePlaybackController: ObservableObject {
    weak var player: AVPlayer?

    func setRate(_ rate: Double) {
        guard let player else { return }
        let rate = wamdaClamped(rate, 0.5, 2, fallback: 1)
        player.defaultRate = Float(rate)
        if player.rate != 0 {
            player.rate = Float(rate)
        }
    }

    func pause() {
        player?.pause()
    }

    /// Exit teardown, run under the exit fade before
    /// dismissal: pause + release the item so AVKit starts
    /// restoring display criteria while the screen is
    /// already black, not after the cover is gone.
    func teardown() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        player?.seek(to: CMTime(
            seconds: wamdaClamped(seconds, 0, 12 * 3600),
            preferredTimescale: 600))
    }

    /// Embedded (legible) subtitle options as display labels.
    func embeddedSubtitleLabels() async -> [String] {
        guard let item = player?.currentItem,
              let group = try? await item.asset
                .loadMediaSelectionGroup(for: .legible)
        else { return [] }
        return group.options.map { $0.displayName }
    }

    /// Select the embedded subtitle track matching the preferred
    /// language (or a specific label). Returns true only when a
    /// matching option exists and is the selected one — no
    /// silent fallback to the first track in another language.
    /// External add-on files cannot be attached on the native path.
    func syncEmbeddedSubtitles(preferredLanguage: String,
                               label: String? = nil) async -> Bool {
        guard let item = player?.currentItem,
              let group = try? await item.asset
                .loadMediaSelectionGroup(for: .legible),
              !group.options.isEmpty else { return false }
        let pick = group.options.first { option in
            if let label { return option.displayName == label }
            let code = option.locale?.language.languageCode?
                .identifier ?? ""
            return wamdaLanguageMatches(code,
                                        preferred: preferredLanguage)
                || wamdaLanguageMatches(option.displayName,
                                        preferred: preferredLanguage)
        }
        guard let pick else { return false }
        item.select(pick, in: group)
        return item.currentMediaSelection.selectedMediaOption(
            in: group)?.displayName == pick.displayName
    }

    /// Apply the preferred audio/subtitle languages to the
    /// native item's media-selection groups. "original" leaves
    /// the stream's own default untouched; a language with no
    /// matching track also leaves the default (never forces a
    /// wrong-language track).
    func applyPreferredTracks(audioLanguage: String,
                              subtitleLanguage: String) async {
        guard let item = player?.currentItem else { return }
        if audioLanguage != "original",
           let group = try? await item.asset
               .loadMediaSelectionGroup(for: .audible),
           let pick = group.options.first(where: { option in
               let code = option.locale?.language.languageCode?
                   .identifier ?? ""
               return wamdaLanguageMatches(
                   code, preferred: audioLanguage)
                   || wamdaLanguageMatches(
                       option.displayName,
                       preferred: audioLanguage)
           }) {
            item.select(pick, in: group)
        }
        if subtitleLanguage != "original" {
            _ = await syncEmbeddedSubtitles(
                preferredLanguage: subtitleLanguage)
        }
    }
}

struct NativePlayerView: UIViewControllerRepresentable {
    let url: URL
    var headers: [String: String] = [:]
    /// Parsed DV/HDR label for the stats overlay (AVKit
    /// exposes no presented-format publisher to the host).
    var hdrHintLabel: String = ""
    var startPosition: Double = 0
    var controller: NativePlaybackController? = nil
    var speed: Double = 1.0
    var preferredAudioLanguage: String = "original"
    var preferredSubtitleLanguage: String = "original"
    /// Host chrome visibility drives AVKit's own controls so
    /// the two never compete / show independently.
    var controlsVisible: Bool = true
    var matchContentEnabled: Bool = true
    var onProgress: (Double, Double) -> Void = { _, _ in }
    var onFailure: () -> Void = {}
    var onStats: (PlaybackStats) -> Void = { _ in }
    var onPlayingChange: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(onProgress: onProgress, onFailure: onFailure,
                    onStats: onStats, hdrHintLabel: hdrHintLabel,
                    onPlayingChange: onPlayingChange)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let asset: AVURLAsset
        if headers.isEmpty {
            asset = AVURLAsset(url: url)
        } else {
            asset = AVURLAsset(
                url: url,
                options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }
        let item = AVPlayerItem(asset: asset)
        // Items 29/39: never downscale or cap bitrate on the
        // native path either — .zero resolution / 0 peak bitrate
        // mean "no limit", so DV P5/P8.1 and 4K HLS reach the
        // LG C2 untouched. Deep forward buffer rides out spikes;
        // stalling-minimisation stays on for smooth start.
        item.preferredMaximumResolution = .zero
        item.preferredPeakBitRate = 0
        item.preferredForwardBufferDuration = 30
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = controlsVisible
        // Match Content only when the user enabled it (was
        // forced on, ignoring the setting the remux path honours).
        controller.appliesPreferredDisplayCriteriaAutomatically =
            matchContentEnabled
        context.coordinator.observe(player: player, item: item)
        context.coordinator.desiredSpeed = speed
        self.controller?.player = player
        if let controller = self.controller {
            let audio = preferredAudioLanguage
            let subtitle = preferredSubtitleLanguage
            Task {
                await controller.applyPreferredTracks(
                    audioLanguage: audio,
                    subtitleLanguage: subtitle)
            }
        }
        let start = wamdaClamped(startPosition, 0, 12 * 3600)
        if start > 1 {
            player.seek(to: CMTime(seconds: start,
                                   preferredTimescale: 600))
        }
        let rate = wamdaClamped(speed, 0.5, 2, fallback: 1)
        player.defaultRate = Float(rate)
        player.play()
        if rate != 1.0 {
            player.rate = Float(rate)
        }
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        self.controller?.player = controller.player
        if controller.showsPlaybackControls != controlsVisible {
            controller.showsPlaybackControls = controlsVisible
        }
        controller.appliesPreferredDisplayCriteriaAutomatically =
            matchContentEnabled
        // Refresh callbacks so they see current host state,
        // and actually apply speed changes: this used to be a
        // no-op, so the settings default speed (loaded after
        // the view was created) never reached AVPlayer.
        context.coordinator.onProgress = onProgress
        context.coordinator.onFailure = onFailure
        context.coordinator.onStats = onStats
        context.coordinator.onPlayingChange = onPlayingChange
        // Apply only when the HOST speed changed, so a rate
        // picked in AVKit's own menu is not fought every
        // re-render.
        let rate = wamdaClamped(speed, 0.5, 2, fallback: 1)
        if abs(context.coordinator.desiredSpeed - rate) > 0.001,
           let player = controller.player {
            player.defaultRate = Float(rate)
            if player.rate != 0 {
                player.rate = Float(rate)
            }
        }
        context.coordinator.desiredSpeed = rate
        // Re-apply track preferences once ready (make-time
        // attempt can race item readiness and find no groups).
        if let host = self.controller {
            let audio = preferredAudioLanguage
            let subtitle = preferredSubtitleLanguage
            context.coordinator.onReady = {
                Task {
                    await host.applyPreferredTracks(
                        audioLanguage: audio,
                        subtitleLanguage: subtitle)
                }
            }
        }
    }

    static func dismantleUIViewController(
        _ controller: AVPlayerViewController, coordinator: Coordinator
    ) {
        coordinator.stop()
        controller.player?.pause()
        controller.player = nil
    }

    final class Coordinator {
        private var statusObservation: NSKeyValueObservation?
        private var rateObservation: NSKeyValueObservation?
        private var timeObserver: Any?
        private weak var player: AVPlayer?
        private var didReportFailure = false
        var onProgress: (Double, Double) -> Void
        var onFailure: () -> Void
        var onStats: (PlaybackStats) -> Void
        var onPlayingChange: (Bool) -> Void
        private let hdrHintLabel: String
        private var statsTimer: Timer?
        /// Host-chosen speed, re-asserted when the item becomes
        /// ready (AVPlayer can drop a rate set before then).
        var desiredSpeed: Double = 1.0
        var onReady: (() -> Void)?
        private var didApplyReady = false
        private var endObserver: NSObjectProtocol?
        private var loadStartedAt = Date()
        private var lastAdvanceAt = Date()
        private var lastAdvanceTime: Double = -1

        init(onProgress: @escaping (Double, Double) -> Void,
             onFailure: @escaping () -> Void,
             onStats: @escaping (PlaybackStats) -> Void = { _ in },
             hdrHintLabel: String = "",
             onPlayingChange: @escaping (Bool) -> Void = { _ in }) {
            self.onProgress = onProgress
            self.onFailure = onFailure
            self.onStats = onStats
            self.hdrHintLabel = hdrHintLabel
            self.onPlayingChange = onPlayingChange
        }

        func observe(player: AVPlayer, item: AVPlayerItem) {
            self.player = player
            statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if item.status == .readyToPlay,
                       let player = self.player {
                        let rate = wamdaClamped(
                            self.desiredSpeed, 0.5, 2, fallback: 1)
                        player.defaultRate = Float(rate)
                        if player.rate != 0 {
                            player.rate = Float(rate)
                        }
                        if !self.didApplyReady {
                            self.didApplyReady = true
                            self.onReady?()
                        }
                    }
                    guard item.status == .failed,
                          !self.didReportFailure else { return }
                    self.didReportFailure = true
                    self.onFailure()
                }
            }
            // Real play/pause state for the host emblem:
            // waiting-to-play (rebuffering) is not paused.
            rateObservation = player.observe(
                \.timeControlStatus, options: [.new]
            ) { [weak self] player, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.onPlayingChange(
                        player.timeControlStatus != .paused)
                }
            }
            loadStartedAt = Date()
            lastAdvanceAt = Date()
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item, queue: .main
            ) { [weak self] _ in
                guard let self,
                      let item = self.player?.currentItem
                else { return }
                let duration = item.duration.seconds
                if duration.isFinite, duration > 0 {
                    self.onProgress(duration, duration)
                }
                self.onPlayingChange(false)
            }
            statsTimer = Timer.scheduledTimer(
                withTimeInterval: 1, repeats: true
            ) { [weak self] _ in
                self?.publishStats()
                self?.watchdog()
            }
            // 1 s tick: at 5 s the host's pause watchdog fired
            // between ticks (emblem blink) and skip windows /
            // resume / remaining time all moved in 5 s jumps.
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 1, preferredTimescale: 600),
                queue: .main
            ) { [weak self] time in
                guard let self, let item = self.player?.currentItem else { return }
                let duration = item.duration.seconds
                if duration.isFinite, duration > 0,
                   time.seconds.isFinite {
                    self.onProgress(
                        wamdaClamped(time.seconds, 0, duration),
                        duration)
                }
            }
        }

        /// Native hang watchdog (remux already had one): no
        /// ready item in 45 s, or playhead frozen 60 s while
        /// supposedly playing, reports failure for fallback.
        /// Paused/waiting-at-end are exempt.
        private func watchdog() {
            guard !didReportFailure, let player,
                  let item = player.currentItem else { return }
            let now = player.currentTime().seconds
            if now.isFinite,
               abs(now - lastAdvanceTime) > 0.5 {
                lastAdvanceTime = now
                lastAdvanceAt = Date()
            }
            if item.status != .readyToPlay {
                if Date().timeIntervalSince(loadStartedAt) > 45 {
                    didReportFailure = true
                    onFailure()
                }
                return
            }
            let duration = item.duration.seconds
            if player.timeControlStatus != .paused,
               duration.isFinite, now < duration - 10,
               Date().timeIntervalSince(lastAdvanceAt) > 60 {
                didReportFailure = true
                onFailure()
            }
        }

        private func publishStats() {
            guard let player, let item = player.currentItem else { return }
            var stats = PlaybackStats()
            // Title-parsed hint, not a measured presented
            // format: label it as source info, honestly.
            stats.hdrLabel = hdrHintLabel.isEmpty
                ? "" : hdrHintLabel + " (source)" 
            if let event = item.accessLog()?.events.last {
                let observed = event.observedBitrate
                let indicated = event.indicatedBitrate
                let bitrate = observed > 0 ? observed : indicated
                if bitrate.isFinite, bitrate > 0 {
                    stats.bitrateMbps = bitrate / 1_000_000
                    stats.bitrateIsEstimate = observed <= 0
                }
                if event.numberOfDroppedVideoFrames >= 0 {
                    stats.droppedFrames = event.numberOfDroppedVideoFrames
                }
            }
            let size = item.presentationSize
            if size.width.isFinite, size.height.isFinite,
               size.width > 0, size.height > 0 {
                stats.resolutionLabel =
                    "\(Int(size.width))×\(Int(size.height))"
            }
            // Buffer ahead = end of the loaded range that
            // CONTAINS the playhead, minus the playhead. The
            // first range is often behind the playhead after a
            // seek/resume, which reported 0 (or a stale span).
            let now = player.currentTime().seconds
            if let range = item.loadedTimeRanges
                .map(\.timeRangeValue)
                .first(where: {
                    $0.start.seconds <= now + 1
                        && now <= $0.start.seconds
                            + $0.duration.seconds + 1
                }) {
                let buffer = range.start.seconds
                    + range.duration.seconds - now
                stats.bufferSeconds = buffer.isFinite
                    ? min(max(0, buffer), 3600) : nil
            }
            if let track = item.tracks.first(where: {
                $0.assetTrack?.mediaType == .video
            }), let format = track.assetTrack?
                .formatDescriptions.first {
                let subtype = CMFormatDescriptionGetMediaSubType(
                    format as! CMFormatDescription)
                stats.codecLabel = Self.fourCC(subtype)
            }
            onStats(stats)
        }

        private static func fourCC(_ value: FourCharCode) -> String {
            let chars: [Character] = [24, 16, 8, 0].map {
                Character(UnicodeScalar(
                    UInt8((value >> $0) & 0xFF)))
            }
            switch String(chars) {
            case "hvc1", "hev1": return "HEVC"
            case "avc1": return "H.264"
            case "av01": return "AV1"
            case "vp09": return "VP9"
            default: return String(chars)
            }
        }

        func stop() {
            if let endObserver {
                NotificationCenter.default
                    .removeObserver(endObserver)
            }
            endObserver = nil
            onReady = nil
            statsTimer?.invalidate()
            statsTimer = nil
            statusObservation?.invalidate()
            rateObservation?.invalidate()
            rateObservation = nil
            if let timeObserver, let player {
                player.removeTimeObserver(timeObserver)
            }
            timeObserver = nil
        }
    }
}

// MARK: - Remux engine (AetherEngine)

/// One AetherEngine for the app's lifetime, per the host guide: reuse it
/// for every title instead of rebuilding the audio session and display
/// criteria controller per playback.
@MainActor
final class RemuxEngineHost {
    static let shared = RemuxEngineHost()
    let engine: AetherEngine?
    /// Lease: only the presentation that most recently claimed
    /// the shared engine may stop it. An old view disappearing
    /// after a new title claimed the engine must not stop the
    /// new playback.
    private var ownerID: UUID?
    func claim() -> UUID {
        let id = UUID()
        ownerID = id
        return id
    }
    func isOwner(_ id: UUID?) -> Bool {
        id != nil && id == ownerID
    }

    private init() {
        do {
            let engine = try AetherEngine()
            // Bare AetherPlayerSurface (no AVPlayerViewController), so the
            // engine activates the audio session itself after the TV's
            // mode switch, right before play.
            engine.nativeAudioSessionActivationEnabled = true
            // Wamda plays no audio of its own; release the session on stop
            // so a receiver/TV does not hold the last audio frame.
            engine.deactivatesAudioSessionOnStop = true
            self.engine = engine
        } catch {
            self.engine = nil
        }
    }
}

/// Custom transport UI over AetherPlayerSurface. AetherEngine ships no
/// controls; the host draws them and reads published state.
struct RemuxPlayerView: View {
    @EnvironmentObject private var store: AppStore
    let request: PlaybackRequest
    let url: URL
    var startPosition: Double = 0
    var speed: Double = 1.0
    var subtitleOffsetMs: Int = 0
    var audioOffsetMs: Int = 0
    var pauseCommand: Int = 0
    /// Remote play/pause press (host command): bump to toggle.
    var togglePlayNonce: Int = 0
    /// Host chrome state (item 28 auto-hide) + interaction ping
    /// that restarts the host's hide timer on any control press.
    var controlsVisible: Bool = true
    var onInteraction: () -> Void = {}
    /// Host-driven seek (skip segments): set target, bump nonce.
    var seekTarget: Double = 0
    var seekNonce: Int = 0
    /// Subtitle track to select (chosen file trackName or embedded
    /// label); bump nonce to re-apply during playback.
    var subtitleSelectionName: String? = nil
    var subtitleSelectionNonce: Int = 0
    var onSubtitleTracks: ([String], String?) -> Void = { _, _ in }
    var onProgress: (Double, Double) -> Void = { _, _ in }
    var onFailure: () -> Void = {}
    var onPlayingChange: (Bool) -> Void = { _ in }
    /// Host exit teardown: bump to stop the engine (under
    /// the host's exit fade, before dismissal).
    var stopNonce: Int = 0
    /// Episode controls (nil = no such episode, button disabled).
    var onNextEpisode: (() -> Void)? = nil
    var onPreviousEpisode: (() -> Void)? = nil
    var onClose: () -> Void = {}
    var onStats: (PlaybackStats) -> Void = { _ in }

    @State private var state: PlaybackState = .idle
    @State private var currentTime: Double = 0
    @State private var sourceTime: Double = 0
    @State private var duration: Double = 0
    @State private var videoFormatLabel: String = ""
    @State private var audioTracks: [TrackInfo] = []
    @State private var subtitleTracks: [TrackInfo] = []
    @State private var activeAudioID: Int?
    @State private var activeSubtitleID: Int?
    @State private var cues: [SubtitleCue] = []
    @State private var hasFirstFrame = false
    @State private var loadError: String?
    @State private var didReportFailure = false
    @State private var lastProgressSecond = -1
    @State private var bufferedPosition: Double = 0
    /// Which transport control holds focus; any focus move is a
    /// remote press, so it restarts the host auto-hide timer.
    /// 0 = time bar (scrub), 1...7 = transport, 8/9/10 = audio /
    /// subtitles / source under the bar, 11 = close.
    @FocusState private var focusedControl: Int?
    // Scrubbing: presses accumulate into scrubTarget with a
    // preview bubble; the engine seek commits after a short
    // idle pause (or Select), so rapid presses glide instead
    // of stutter-seeking the remux engine on every press.
    @State private var scrubTarget: Double?
    @State private var scrubStartTime: Double = 0
    @State private var scrubDirection: Double = 1
    @State private var scrubRepeatCount = 0
    @State private var lastScrubPressAt = Date.distantPast
    @State private var scrubGeneration = 0
    @State private var scrubCommitTask: Task<Void, Never>?
    @StateObject private var thumbnailProvider =
        SeekThumbnailProvider()
    /// Engine stopped once per presentation: the host exit
    /// teardown stops it under the fade; onDisappear must
    /// not stop it AGAIN during dismissal (a second heavy
    /// stop on the dismissal frame was part of the black
    /// hang). Engine-fallback disappearance still stops.
    @State private var didStopEngine = false
    /// Preference application is one-shot per load: re-applying
    /// on every track-list publish would undo the viewer's
    /// manual audio/subtitle switch (incl. subtitles off).
    @State private var lastAppliedSubtitleNonce = -1
    @State private var didApplyAudioPreference = false
    @State private var didApplySubtitleFormatPreference = false
    /// Hang watchdog bookkeeping (see loadWatchdog).
    @State private var loadStartedAt = Date()
    @State private var lastAdvanceAt = Date()
    @State private var lastAdvanceTime: Double = -1
    @State private var lastPublishedBufferSecond = -1
    /// The shared engine still publishes the PREVIOUS title's
    /// track lists until this load completes; preference
    /// application and host track reporting wait for it.
    @State private var loadCompleted = false
    @State private var engineOwnerID: UUID?
    @State private var seekTask: Task<Void, Never>?

    private func stopEngineOnce() {
        guard !didStopEngine else { return }
        didStopEngine = true
        seekTask?.cancel()
        if RemuxEngineHost.shared.isOwner(engineOwnerID) {
            engine?.stop()
        }
    }

    /// What the time bar / labels show: the scrub target while
    /// scrubbing, otherwise the live playhead.
    private var displayTime: Double { scrubTarget ?? currentTime }

    private var engine: AetherEngine? { RemuxEngineHost.shared.engine }
    private var isPlaying: Bool { state == .playing }
    private var isLoading: Bool {
        !hasFirstFrame || state == .loading || state == .seeking
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let engine {
                AetherPlayerSurface(engine: engine)
                    .ignoresSafeArea()
                    .onReceive(engine.$state) { newState in
                        // Previous title's state replays on the
                        // shared engine; ignore until our load.
                        guard loadCompleted else { return }
                        state = newState
                        if newState == .playing {
                            onPlayingChange(true)
                        } else if String(describing: newState)
                            .contains("paused") {
                            onPlayingChange(false)
                        }
                        if case .error(let message) = newState {
                            loadError = message
                            reportFailureOnce()
                        }
                    }
                    .onReceive(engine.clock.$currentTime) { time in
                        guard loadCompleted, time.isFinite
                        else { return }
                        currentTime = max(time, 0)
                        let second = Int(currentTime)
                        if second != lastProgressSecond, duration > 0 {
                            lastProgressSecond = second
                            onProgress(currentTime, duration)
                            publishStats()
                        }
                    }
                    .onReceive(engine.clock.$sourceTime) {
                        if loadCompleted, $0.isFinite {
                            sourceTime = $0
                        }
                    }
                    .onReceive(engine.clock.$bufferedPosition) {
                        guard loadCompleted, $0.isFinite
                        else { return }
                        bufferedPosition = max($0, 0)
                        // Stats must keep moving while paused /
                        // buffering (buffer grows, playhead does
                        // not), throttled to whole seconds.
                        let second = Int(bufferedPosition)
                        if second != lastPublishedBufferSecond {
                            lastPublishedBufferSecond = second
                            publishStats()
                        }
                    }
                    .onReceive(engine.$duration) {
                        if loadCompleted, $0.isFinite, $0 >= 0 {
                            duration = $0
                        }
                    }
                    .onReceive(engine.$videoFormat) {
                        if loadCompleted {
                            videoFormatLabel = Self.formatLabel($0)
                        }
                    }
                    .onReceive(engine.$audioTracks) { tracks in
                        guard loadCompleted else { return }
                        audioTracks = tracks
                        if loadCompleted {
                            applyAudioPreference(engine,
                                                 tracks: tracks)
                        }
                    }
                    .onReceive(engine.$subtitleTracks) { tracks in
                        guard loadCompleted else { return }
                        subtitleTracks = tracks
                        if loadCompleted {
                            reportSubtitleTracks()
                            applySubtitleSelection(engine)
                            applySubtitleFormatPreference(
                                engine, tracks: tracks)
                        }
                    }
                    .onReceive(engine.$activeAudioTrackIndex) {
                        if loadCompleted { activeAudioID = $0 }
                    }
                    .onReceive(engine.$activeSubtitleTrackIndex) {
                        guard loadCompleted else { return }
                        activeSubtitleID = $0
                        if loadCompleted { reportSubtitleTracks() }
                    }
                    .onReceive(engine.$subtitleCues) {
                        if loadCompleted { cues = $0 }
                    }
                    .onReceive(engine.$hasFirstFrameReadyForDisplay) {
                        if loadCompleted { hasFirstFrame = $0 }
                    }
                    .task {
                        engineOwnerID =
                            RemuxEngineHost.shared.claim()
                        await load(engine)
                    }
                    .onChange(of: speed) { newSpeed in
                        engine.setRate(Float(wamdaClamped(
                            newSpeed, 0.5, 2, fallback: 1)))
                    }
                    .onChange(of: audioOffsetMs) { newValue in
                        engine.setAudioDelay(
                            Double(min(max(newValue, -5000),
                                       5000)) / 1000)
                    }
                    .onChange(of: pauseCommand) { _ in
                        engine.pause()
                    }
                    .onChange(of: togglePlayNonce) { _ in
                        if isPlaying { engine.pause() }
                        else { engine.play() }
                    }
                    .onChange(of: seekNonce) { _ in
                        cancelScrub()
                        guard seekTarget.isFinite else { return }
                        let upper = duration > 1
                            ? duration - 1 : max(seekTarget, 0)
                        let target = wamdaClamped(
                            seekTarget, 0, upper)
                        seekTask?.cancel()
                        seekTask = Task {
                            await engine.seek(to: target)
                        }
                    }
                    .onChange(of: subtitleSelectionNonce) { _ in
                        applySubtitleSelection(engine)
                    }
                    .onChange(of: stopNonce) { _ in
                        stopEngineOnce()
                    }
                    .onDisappear {
                        scrubCommitTask?.cancel()
                        seekTask?.cancel()
                        thumbnailProvider.cancel()
                        stopEngineOnce()
                    }
            }

            subtitleOverlay
            if isLoading, loadError == nil { loadingOverlay }
            VStack(spacing: 0) {
                topBar
                Spacer()
                transportBar
                belowBarRow
                    .padding(.top,
                             PlayerChromeLayout.belowRowSpacing)
            }
            .frame(maxWidth: PlayerChromeLayout.barMaxWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 60)
            .padding(.top, 56)
            .padding(.bottom, PlayerChromeLayout.bottomPadding)
            // Chrome + time indicator auto-hide together; hidden
            // controls are unfocusable so Select cannot hit an
            // invisible button. Any remote press brings it back
            // (host press observer + focus moves + play/pause).
            .opacity(controlsVisible ? 1 : 0)
            .focusable(controlsVisible)
            .disabled(!controlsVisible)
            .allowsHitTesting(controlsVisible)
            .animation(.easeOut(duration: 0.25),
                       value: controlsVisible)
            .environment(\.layoutDirection,
                         store.settings.language.layoutDirection)
            .onChange(of: focusedControl) { control in
                // Focus ARRIVING somewhere is a remote press;
                // focus clearing is chrome hiding, not a press
                // (counting it would instantly re-show the bar).
                if control != nil { onInteraction() }
            }
            .onChange(of: controlsVisible) { visible in
                if visible {
                    // Land on play/pause when chrome reappears.
                    focusedControl = 4
                } else {
                    // Release transport focus so the host's
                    // hidden anchor / skip button is the single
                    // focus owner while chrome is hidden. A
                    // scrub still open when chrome hides (Menu)
                    // is discarded, not committed.
                    focusedControl = nil
                    cancelScrub()
                }
            }
            .onAppear {
                // Default focus on entry is play/pause too
                // (controls start visible, so onChange never fires).
                if controlsVisible { focusedControl = 4 }
                thumbnailProvider.configure(
                    url: url,
                    headers: request.stream.requestHeaders)
                if engine == nil {
                    // Engine failed to initialise: fall back
                    // instead of hanging on a black screen.
                    loadError = "engine unavailable"
                    reportFailureOnce()
                }
            }
            .task { await loadWatchdog() }
            .task {
                // Menus vs auto-hide: while focus rests on a
                // below-bar menu (audio/subtitles/source), keep
                // chrome alive so it cannot hide mid-browsing.
                while !Task.isCancelled {
                    try? await Task.sleep(
                        nanoseconds: 2_000_000_000)
                    if controlsVisible,
                       let focusedControl,
                       [8, 9, 10].contains(focusedControl) {
                        onInteraction()
                    }
                }
            }
        }
    }

    // MARK: Loading

    private func load(_ engine: AetherEngine) async {
        loadStartedAt = Date()
        lastAdvanceAt = Date()
        do {
            let start = wamdaClamped(startPosition, 0, 12 * 3600)
            try await engine.load(
                url: url,
                startPosition: start > 1 ? start : 0,
                options: makeLoadOptions())
            guard !Task.isCancelled,
                  RemuxEngineHost.shared.isOwner(engineOwnerID)
            else { return }
            // Seed from the engine now that publishers are ours.
            duration = wamdaFinite(engine.duration)
            currentTime = wamdaFinite(engine.clock.currentTime)
            hasFirstFrame = engine.hasFirstFrameReadyForDisplay
            state = engine.state
            audioTracks = engine.audioTracks
            subtitleTracks = engine.subtitleTracks
            activeAudioID = engine.activeAudioTrackIndex
            activeSubtitleID = engine.activeSubtitleTrackIndex
            loadCompleted = true
            applyTrackPreferences(engine)
            reportSubtitleTracks()
            let rate = wamdaClamped(speed, 0.5, 2, fallback: 1)
            if rate != 1.0 {
                engine.setRate(Float(rate))
            }
            publishStats()
        } catch is CancellationError {
            // A newer load/stop superseded this one — not a failure.
        } catch {
            loadError = "\(error)"
            reportFailureOnce()
        }
    }

    private func reportFailureOnce() {
        guard !didReportFailure else { return }
        didReportFailure = true
        onFailure()
    }

    /// Hang watchdog: a remux load/stall that never errors
    /// used to spin forever with no fallback. Two deadlines:
    /// no first frame within 45 s of load start, or the
    /// playhead not advancing for 60 s while the engine
    /// claims to be playing/loading/seeking (paused, scrub
    /// preview and near-end are exempt). Either reports
    /// failure once, so the host falls back to the native
    /// player at the current resume position (or explains
    /// that both failed).
    private func loadWatchdog() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, !didReportFailure,
                  !didStopEngine, loadError == nil else { return }
            if abs(currentTime - lastAdvanceTime) > 0.5 {
                lastAdvanceTime = currentTime
                lastAdvanceAt = Date()
            }
            if !hasFirstFrame {
                if Date().timeIntervalSince(loadStartedAt) > 45 {
                    loadError = "load timeout"
                    reportFailureOnce()
                    return
                }
                continue
            }
            let stalled = state == .playing
                || state == .loading || state == .seeking
            if !stalled || scrubTarget != nil {
                // Paused / scrub-preview time never counts
                // toward the stall deadline.
                lastAdvanceAt = Date()
                continue
            }
            if duration > 0,
               currentTime < duration - 10,
               Date().timeIntervalSince(lastAdvanceAt) > 60 {
                loadError = "playback stall timeout"
                reportFailureOnce()
                return
            }
        }
    }

    private func makeLoadOptions() -> LoadOptions {
        let settings = store.settings
        var options = LoadOptions()

        // Add-on proxy headers (Referer/User-Agent/Authorization…) are sent
        // with every demux/range/segment fetch.
        options.httpHeaders = request.stream.requestHeaders
        // Per-title audio offset (lip-sync), adjustable live via
        // engine.setAudioDelay.
        options.audioDelaySeconds = Double(min(max(audioOffsetMs, -5000), 5000)) / 1000

        // Deep forward buffer for 55–110+ Mbps remux spikes.
        if store.cinemaModeActive {
            // Cinema preset: deepest buffer regardless of setting.
            options.forwardBufferSegments =
                BufferSizeChoice.maximum.forwardBufferSegments
            options.sessionCacheByteBudget =
                Int(BufferSizeChoice.maximum.sessionCacheByteBudget)
        } else {
            options.forwardBufferSegments = settings.bufferSize.forwardBufferSegments
            options.sessionCacheByteBudget = Int(settings.bufferSize.sessionCacheByteBudget)
        }
        // Caps: maximum preset (75 segments / 4 GB) can starve
        // tvOS storage/memory on long remuxes; bound both and
        // do not retain the session cache after stop.
        options.forwardBufferSegments = min(
            max(options.forwardBufferSegments, 5), 45)
        options.sessionCacheByteBudget = min(
            max(options.sessionCacheByteBudget, 64 * 1024 * 1024),
            2 * 1024 * 1024 * 1024)
        options.retainsSessionCacheAfterStop = false

        // Display: engine drives the Match Content switch (frame rate +
        // dynamic range) before the item loads — required for reliable
        // DV/HDR on current tvOS. LG C2 presents Dolby Vision, HDR10, HLG;
        // it has no HDR10+, so HDR10+ sources present their HDR10 base
        // layer (strip the dynamic metadata so nothing half-applies).
        options.matchContentEnabled = settings.matchContentEnabled
        options.panelPresentsDolbyVision = settings.panelPresentsDolbyVision
        options.hdr10PlusHandling = .strip
        // Profile 7 FEL: fold the enhancement layer into the 8.1 RPU
        // (DolbyVisionFelCurves trait) instead of the dual-layer composer.
        options.foldsDolbyVisionFEL = true

        // Languages: pick audio at load (a later switch costs a
        // reload). Audio gets NO English fallback — an English
        // dub must not beat the original track when the
        // preferred language is absent. Subtitles keep English
        // as second choice. "original" sets no preference.
        if settings.preferredAudioLanguage != "original" {
            options.preferredAudioLanguages = [
                settings.preferredAudioLanguage]
        }
        if settings.preferredSubtitleLanguage != "original" {
            options.preferredSubtitleLanguages =
                settings.preferredSubtitleLanguage == "en"
                ? ["en"]
                : [settings.preferredSubtitleLanguage, "en"]
        }

        // External subtitles from add-ons join the track list (and native
        // renditions for PiP/AirPlay).
        options.externalSubtitles = request.subtitles.compactMap { subtitle in
            guard let subtitleURL = URL(string: subtitle.url) else { return nil }
            return ExternalSubtitleTrack(
                url: subtitleURL, name: subtitle.trackName,
                language: subtitle.lang)
        }
        // Host draws cues itself; preparing native renditions
        // for every external file competes with playback.
        options.prepareNativeSubtitles = false

        // Audio for TV speakers: decode TrueHD/DTS internally (the C2
        // cannot), downmix to stereo, lift dialogue. No height rendering.
        switch settings.audioOutput {
        case .tvSpeakers, .tvSpeakersNight:
            options.audioBridgeMode = .surroundCompat
            options.audioShaping = AudioShaping(
                maxChannels: 2,
                dialogueGainDB: settings.dialogueBoost ? 3 : 0,
                compressor: settings.audioOutput == .tvSpeakersNight
                    ? AudioShaping.Compressor.night : nil,
                loudnessTargetLUFS: settings.loudnessNormalization ? -23 : nil,
                lfeMixDB: -6)
        case .surround:
            options.audioBridgeMode = .surroundCompat
            options.audioShaping = AudioShaping(
                dialogueGainDB: settings.dialogueBoost ? 2 : 0,
                loudnessTargetLUFS: settings.loudnessNormalization ? -23 : nil)
        case .losslessPCM:
            options.audioBridgeMode = .lossless
            // Lossless means unshaped: no dialogue gain or
            // loudness processing on this path.
            options.audioShaping = AudioShaping(
                dialogueGainDB: 0, loudnessTargetLUFS: nil)
        }
        return options
    }

    /// Codec/format preferences the engine's language pick cannot express:
    /// applied once after load by selecting the matching track.
    private func reportSubtitleTracks() {
        let labels = subtitleTracks.map {
            trackLabel([$0], activeID: $0.id, fallback: "—")
        }
        let active = subtitleTracks
            .first { $0.id == activeSubtitleID }
            .map { trackLabel([$0], activeID: $0.id, fallback: "—") }
        onSubtitleTracks(labels, active)
    }

    /// Select the host-chosen subtitle track by exact track name
    /// (chosen external file) or label/language match (embedded).
    /// One-shot per selection nonce: track-list republishes must
    /// not undo a manual switch / subtitles-off in the bar.
    /// The host seeds subtitleSelectionName from the request
    /// before mount, so there is no request fallback here —
    /// that fallback used to undo "Automatic" clearing it.
    private func applySubtitleSelection(_ engine: AetherEngine) {
        guard subtitleSelectionNonce != lastAppliedSubtitleNonce,
              let wanted = subtitleSelectionName else { return }
        if let track = engine.subtitleTracks.first(where: {
            ($0.name ?? "") == wanted
                || trackLabel([$0], activeID: $0.id, fallback: "")
                    == wanted
        }) {
            lastAppliedSubtitleNonce = subtitleSelectionNonce
            if track.id != engine.activeSubtitleTrackIndex {
                engine.selectSubtitleTrack(index: track.id)
            }
        }
        // Track not in the list yet: leave the nonce unapplied
        // so the next track-list publish retries.
    }

    private func applyTrackPreferences(_ engine: AetherEngine) {
        // Force re-evaluation against THIS title's tracks,
        // whatever the shared engine published before load.
        lastAppliedSubtitleNonce = -1
        didApplyAudioPreference = false
        didApplySubtitleFormatPreference = false
        applySubtitleSelection(engine)
        applyAudioPreference(engine, tracks: engine.audioTracks)
        applySubtitleFormatPreference(
            engine, tracks: engine.subtitleTracks)
    }

    /// Preferred audio codec, within the preferred language:
    /// codec must never pull in a wrong-language track over a
    /// preferred-language one. One-shot, and retried when the
    /// track list first arrives after load.
    private func applyAudioPreference(_ engine: AetherEngine,
                                      tracks: [TrackInfo]) {
        guard !didApplyAudioPreference, !tracks.isEmpty else {
            return
        }
        didApplyAudioPreference = true
        let settings = store.settings
        guard settings.preferredAudioCodec != .auto else { return }
        let wanted: [String]
        switch settings.preferredAudioCodec {
        case .trueHD: wanted = ["truehd", "true hd", "mlp"]
        case .dts: wanted = ["dts", "dca"]
        case .eac3: wanted = ["eac3", "e-ac-3", "ec-3"]
        case .auto: wanted = []
        }
        let codecMatches = tracks.filter { track in
            let codec = (track.codec ?? "").lowercased()
            let profile = (track.profile ?? "").lowercased()
            return wanted.contains {
                codec.contains($0) || profile.contains($0)
            }
        }
        let language = settings.preferredAudioLanguage
        let activeLanguage = tracks.first {
            $0.id == engine.activeAudioTrackIndex
        }?.language
        let pick = codecMatches.first {
                language != "original" && (
                    wamdaLanguageMatches($0.language,
                                         preferred: language)
                    || wamdaLanguageMatches($0.name,
                                            preferred: language))
            } ?? codecMatches.first {
                // Keep the engine's chosen language; codec
                // preference alone must not switch language.
                activeLanguage != nil
                    && $0.language == activeLanguage
            } ?? (language == "original"
                  ? codecMatches.first : nil)
        // No codec match in the preferred language: keep the
        // engine's language pick instead of switching language
        // for a codec.
        if let pick, pick.id != engine.activeAudioTrackIndex {
            engine.selectAudioTrack(index: pick.id)
        }
    }

    /// Preferred subtitle format, within the preferred
    /// language, and never overriding an explicitly chosen
    /// subtitle file/track. One-shot per load.
    private func applySubtitleFormatPreference(
        _ engine: AetherEngine, tracks: [TrackInfo]
    ) {
        guard !didApplySubtitleFormatPreference,
              !tracks.isEmpty else { return }
        didApplySubtitleFormatPreference = true
        let settings = store.settings
        guard settings.subtitleFormat != .auto,
              subtitleSelectionName == nil else { return }
        let wanted: [String]
        switch settings.subtitleFormat {
        case .pgs: wanted = ["pgs", "hdmv"]
        case .ass: wanted = ["ass", "ssa"]
        case .text: wanted = ["subrip", "srt", "webvtt", "vtt", "mov_text"]
        case .auto: wanted = []
        }
        let language = settings.preferredSubtitleLanguage
        let candidates = tracks.filter { track in
            let codec = (track.codec ?? "").lowercased()
            return wanted.contains { codec.contains($0) }
        }
        let pick = candidates.first {
                language != "original" && (
                    wamdaLanguageMatches($0.language,
                                         preferred: language)
                    || wamdaLanguageMatches($0.name,
                                            preferred: language))
            } ?? candidates.first {
                // Engine subtitle fallback is English; format
                // preference applies within it too.
                language != "original" && language != "en"
                    && (wamdaLanguageMatches($0.language,
                                             preferred: "en")
                        || wamdaLanguageMatches($0.name,
                                                preferred: "en"))
            } ?? (language == "original"
                  ? candidates.first : nil)
        if let pick, pick.id != engine.activeSubtitleTrackIndex {
            engine.selectSubtitleTrack(index: pick.id)
        }
    }

    // MARK: Overlays

    private var topBar: some View {
        HStack(spacing: 24) {
            // Title lives above the time bar only (was
            // duplicated here and in the transport bar).
            Spacer()
            Button {
                // Host fades to black, THEN stops the engine
                // and dismisses. Stopping here first cut the
                // surface to black and hung on it.
                onClose()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 40))
                    .padding(6)
            }
            .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 26, scale: 1.1))
            .foregroundColor(.white.opacity(0.85))
            .focused($focusedControl, equals: 11)
        }
    }

    /// Buffering: a lone spinning indicator, nothing else —
    /// no card, no text over the picture.
    private var loadingOverlay: some View {
        ProgressView()
            .progressViewStyle(.circular)
            .tint(.white)
            .scaleEffect(1.8)
            .shadow(color: .black.opacity(0.6), radius: 12)
            .allowsHitTesting(false)
    }

    /// Host-drawn subtitles: text cues styled per settings, PGS bitmap
    /// cues drawn as images. Cues are stamped in source PTS, so they are
    /// filtered against clock.sourceTime.
    @ViewBuilder
    private var subtitleOverlay: some View {
        // Subtitle offset: +ms shows subtitles later.
        let offset = Double(min(max(subtitleOffsetMs, -5000),
                                5000)) / 1000
        let effectiveTime = wamdaFinite(sourceTime) - offset
        let active = Array(cues.filter {
            $0.startTime.isFinite && $0.endTime.isFinite
                && $0.endTime > $0.startTime
                && $0.startTime <= effectiveTime
                && effectiveTime <= $0.endTime
        }.prefix(2))
        if !active.isEmpty {
            VStack {
                if store.settings.subtitlePosition != .center { Spacer() }
                ForEach(active, id: \.id) { cue in
                    cueView(cue)
                }
                if store.settings.subtitlePosition == .lowerThird {
                    Spacer().frame(height: controlsVisible
                        ? PlayerChromeLayout.skipBottomPaddingVisible + 80
                        : 150)
                } else if store.settings.subtitlePosition == .center {
                    Spacer()
                } else {
                    // Bottom is BELOW lower-third in both states.
                    Spacer().frame(height: controlsVisible
                        ? PlayerChromeLayout.skipBottomPaddingVisible
                        : 64)
                }
            }
            .padding(.horizontal, 90)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func cueView(_ cue: SubtitleCue) -> some View {
        // Audit fix: host-drawn subtitles honour the chosen
        // subtitle font and the 30–200% text size, on top of the
        // dedicated subtitle-size step (clamped to stay readable).
        let subtitleScale = min(max(
            store.settings.subtitleScale
                * store.settings.textScale, 0.3), 2.5)
        switch cue.body {
        case .image(let image):
            // PGS bitmap: no font to apply, size still follows.
            Image(decorative: image.cgImage, scale: 1)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 1500,
                       maxHeight: min(max(220 * subtitleScale, 120), 300))
        case .text, .richText:
            if let text = cue.text, !text.isEmpty {
                Text(text)
                    .font(store.settings.subtitleFontChoice.font(
                        size: min(max(40 * subtitleScale, 24), 88),
                        weight: .semibold))
                    .foregroundColor(
                        Color(hex: store.settings.subtitleColorHex) ?? .white)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .background(store.settings.subtitleBackground
                                ? Color.black.opacity(0.65) : Color.clear)
                    .cornerRadius(12)
            }
        }
    }

    /// Time bar: ALWAYS left-to-right, in both languages —
    /// start at the left, fill grows rightwards, current time
    /// at the left, remaining at the right. Focusable: with the
    /// bar focused, left/right scrub (accelerating, with the
    /// preview bubble), Select commits, Up goes to close, Down
    /// back to play/pause.
    private var progressBar: some View {
        let fraction: CGFloat = duration > 0
            && displayTime.isFinite
            ? CGFloat(min(max(displayTime / duration, 0), 1)) : 0
        let bufferedFraction: CGFloat = duration > 0
            && bufferedPosition.isFinite
            ? CGFloat(min(max(bufferedPosition / duration, 0), 1)) : 0
        let scrubbing = scrubTarget != nil
        let focused = focusedControl == 0
        let trackHeight: CGFloat = focused || scrubbing ? 10 : 6
        let knobSize: CGFloat = focused || scrubbing ? 22 : 15
        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.25))
                    .frame(height: trackHeight)
                Capsule()
                    .fill(Color.white.opacity(0.45))
                    .frame(width: geometry.size.width
                           * bufferedFraction, height: trackHeight)
                Capsule()
                    .fill(Color.white)
                    .frame(width: geometry.size.width * fraction,
                           height: trackHeight)
                Circle()
                    .fill(Color.white)
                    .frame(width: knobSize, height: knobSize)
                    .shadow(color: .black.opacity(0.45), radius: 5)
                    .offset(x: geometry.size.width * fraction
                            - knobSize / 2)
            }
            .frame(maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if scrubbing {
                    scrubPreviewBubble
                        .offset(
                            x: min(max(geometry.size.width * fraction
                                       - 150, -100),
                                   max(geometry.size.width - 200,
                                       -100)),
                            y: -188)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: scrubbing)
        }
        .frame(height: 26)
        .environment(\.layoutDirection, .leftToRight)
        .focusable(true)
        .focused($focusedControl, equals: 0)
        .onMoveCommand { direction in
            switch direction {
            case .left:
                scrub(by: -10)
            case .right:
                scrub(by: 10)
            case .up:
                focusedControl = 11
            case .down:
                focusedControl = 4
            @unknown default:
                break
            }
        }
        .onTapGesture { commitScrub() }
        .accessibilityLabel(store.tr(
            "شريط الوقت — يمين ويسار للتنقل",
            "Time bar — left and right to scrub"))
    }

    /// Seek preview bubble floating over the scrub position:
    /// frame thumbnail when the engine/container allows one
    /// (best effort, see SeekThumbnailProvider), always the
    /// target time and signed jump. The previous frame stays
    /// until the next lands, so fast scrubbing reads as fluid
    /// motion rather than flicker.
    private var scrubPreviewBubble: some View {
        let target = scrubTarget ?? currentTime
        // Show the frame only while it actually depicts (near)
        // the labelled target; a stale frame from an earlier
        // scrub position is a wrong preview, so fall back to
        // the placeholder until the matching frame lands.
        let frameMatchesTarget = thumbnailProvider.imageTime
            .map { abs($0 - target) <= 5 } ?? false
        return ZStack(alignment: .bottom) {
            if frameMatchesTarget,
               let image = thumbnailProvider.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 300, height: 169)
                    .clipped()
            } else {
                ZStack {
                    Color.black.opacity(0.55)
                    Image(systemName: "film")
                        .font(.system(size: 40))
                        .foregroundColor(.white.opacity(0.65))
                }
                .frame(width: 300, height: 169)
            }
            Text("\(Self.formatTime(target))  \(Self.deltaText(target - scrubStartTime))")
                .font(.system(size: 22, weight: .semibold,
                              design: .monospaced))
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.72))
                .clipShape(Capsule())
                .padding(.bottom, 10)
        }
        .frame(width: 300, height: 169)
        .clipShape(RoundedRectangle(cornerRadius: 18,
                                    style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18,
                                  style: .continuous)
            .stroke(Color.white.opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.55), radius: 18, y: 8)
        .allowsHitTesting(false)
    }

    private static func deltaText(_ delta: Double) -> String {
        let delta = wamdaFinite(delta)
        let sign = delta < 0 ? "-" : "+"
        let total = Int(min(abs(delta).rounded(), 12 * 3600))
        if total >= 3600 {
            return String(format: "%@%d:%02d:%02d", sign,
                          total / 3600, (total % 3600) / 60,
                          total % 60)
        }
        return String(format: "%@%d:%02d", sign,
                      total / 60, total % 60)
    }

    /// Modern slim glass control bar: one centred floating
    /// capsule — LTR time bar on top, compact transport under
    /// it. Audio / subtitles / source live in the row below
    /// the bar (belowBarRow), skip directly above it.
    private var transportBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Title in its own style above the time bar,
            // episode/year/runtime under it — no synopsis.
            Text(request.title)
                .font(.system(size: 44, weight: .heavy))
                .foregroundColor(.white)
                .lineLimit(1).minimumScaleFactor(0.7)
                .shadow(color: .black.opacity(0.8), radius: 8, y: 2)
            if !request.subtitleLine.isEmpty {
                Text(request.subtitleLine)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundColor(.white.opacity(0.85))
                    .shadow(color: .black.opacity(0.8), radius: 6, y: 1)
            }
            HStack(spacing: 16) {
                Text(Self.formatTime(displayTime))
                    .font(.system(size: 20, design: .monospaced))
                    .frame(minWidth: 92, alignment: .leading)
                    .accessibilityLabel(store.tr(
                        "الوقت الحالي", "Current time"))
                progressBar
                Text("-" + Self.formatTime(
                        max(duration - displayTime, 0)))
                    .font(.system(size: 20, design: .monospaced))
                    .frame(minWidth: 92, alignment: .trailing)
                    .accessibilityLabel(store.tr(
                        "الوقت المتبقي", "Time remaining"))
            }
            .foregroundColor(.white)

            HStack(spacing: 10) {
                if request.type == "series" {
                    transportButton(
                        symbol: "backward.end.fill", focus: 1,
                        label: store.tr("الحلقة السابقة",
                                        "Previous Episode"),
                        enabled: onPreviousEpisode != nil) {
                        onPreviousEpisode?()
                    }
                }
                transportButton(
                    symbol: "gobackward.10", focus: 3,
                    label: store.tr("رجوع ١٠ ثوانٍ",
                                    "Back 10 seconds")) {
                    scrub(by: -10)
                }
                Button {
                    onInteraction()
                    commitScrub()
                    if isPlaying { engine?.pause() }
                    else { engine?.play() }
                } label: {
                    Image(systemName: isPlaying
                          ? "pause.fill" : "play.fill")
                        .font(.system(size: 34))
                        .padding(.horizontal, 24)
                        .padding(.vertical, 8)
                }
                .focused($focusedControl, equals: 4)
                .accessibilityLabel(isPlaying
                    ? store.tr("إيقاف مؤقت", "Pause")
                    : store.tr("تشغيل", "Play"))
                transportButton(
                    symbol: "goforward.10", focus: 5,
                    label: store.tr("تقديم ١٠ ثوانٍ",
                                    "Forward 10 seconds")) {
                    scrub(by: 10)
                }
                if request.type == "series" {
                    transportButton(
                        symbol: "forward.end.fill", focus: 7,
                        label: store.tr("الحلقة التالية",
                                        "Next Episode"),
                        enabled: onNextEpisode != nil) {
                        onNextEpisode?()
                    }
                }
            }
            .font(.system(size: 26))
            .foregroundColor(.white)
            .buttonStyle(SnowyGlassFocusButtonStyle(
                cornerRadius: 14, scale: 1.08))
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 14)
        .frame(height: PlayerChromeLayout.barHeight)
        .opacity(store.cinemaModeActive ? 0.85 : 1)
        .environment(\.layoutDirection, .leftToRight)
    }

    /// Row directly BELOW the bar: remaining / ends-at at the
    /// left; audio, subtitles and source pills grouped at the
    /// physical right (audio rightmost), switchable
    /// mid-episode without leaving playback.
    private var belowBarRow: some View {
        HStack(spacing: 12) {
            if duration > 0, !request.isTrailer {
                let remaining = max(duration - displayTime, 0)
                let finish = Date().addingTimeInterval(
                    remaining / max(speed, 0.1))
                Text(store.tr(
                    "المتبقي \(Self.formatTime(remaining)) • ينتهي الساعة \(Self.clockText(finish))",
                    "\(Self.formatTime(remaining)) left • Ends at \(Self.clockText(finish))"))
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.8),
                            radius: 6, y: 1)
            }
            Spacer()
            sourceMenu
            subtitlesMenu
            audioMenu
        }
        .frame(height: PlayerChromeLayout.belowRowHeight)
        .font(.system(size: 22, weight: .semibold))
        .foregroundColor(.white)
        .buttonStyle(SnowyGlassFocusButtonStyle(
            cornerRadius: 999, scale: 1.06))
        .environment(\.layoutDirection, .leftToRight)
    }

    private static func clockText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private func belowBarPill(_ title: String,
                              symbol: String) -> some View {
        // Transparent, icons only (approved mockup).
        Image(systemName: symbol)
            .font(.system(size: 30))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .shadow(color: .black.opacity(0.8), radius: 6, y: 1)
            .accessibilityLabel(title)
    }

    private var audioMenu: some View {
        Menu {
            if audioTracks.isEmpty {
                Text(store.tr("لا مسارات صوت",
                              "No audio tracks"))
            }
            ForEach(audioTracks, id: \.id) { track in
                Button {
                    onInteraction()
                    engine?.selectAudioTrack(index: track.id)
                } label: {
                    Label(trackLabel([track], activeID: track.id,
                                     fallback: store.tr(
                                        "الصوت", "Audio")),
                          systemImage: track.id == activeAudioID
                              ? "checkmark.circle.fill" : "circle")
                }
            }
        } label: {
            belowBarPill(
                shortTrackLabel(audioTracks,
                                activeID: activeAudioID,
                                fallback: store.tr(
                                    "الصوت", "Audio")),
                symbol: "speaker.wave.2.fill")
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(
            cornerRadius: 999, scale: 1.06))
        .focused($focusedControl, equals: 8)
        .opacity(audioTracks.isEmpty ? 0.45 : 1)
        .accessibilityLabel(store.tr(
            "مسار الصوت — اضغط للتبديل أثناء التشغيل",
            "Audio track — press to switch during playback"))
    }

    private var subtitlesMenu: some View {
        Menu {
            Button {
                onInteraction()
                engine?.clearSubtitle()
            } label: {
                Label(store.tr("إيقاف الترجمة", "Subtitles Off"),
                      systemImage: activeSubtitleID == nil
                          ? "checkmark.circle.fill" : "circle")
            }
            ForEach(subtitleTracks, id: \.id) { track in
                Button {
                    onInteraction()
                    engine?.selectSubtitleTrack(index: track.id)
                } label: {
                    Label(trackLabel([track], activeID: track.id,
                                     fallback: store.tr(
                                        "الترجمة", "Subtitles")),
                          systemImage: track.id == activeSubtitleID
                              ? "checkmark.circle.fill" : "circle")
                }
            }
        } label: {
            belowBarPill(
                activeSubtitleID == nil
                    ? store.tr("الترجمة: إيقاف", "Subtitles: Off")
                    : shortTrackLabel(subtitleTracks,
                                      activeID: activeSubtitleID,
                                      fallback: store.tr(
                                        "الترجمة", "Subtitles")),
                symbol: "captions.bubble.fill")
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(
            cornerRadius: 999, scale: 1.06))
        .focused($focusedControl, equals: 9)
        .opacity(subtitleTracks.isEmpty ? 0.45 : 1)
        .accessibilityLabel(store.tr(
            "الترجمة — اضغط للتبديل أو الإيقاف أثناء التشغيل",
            "Subtitles — press to switch or turn off during playback"))
    }

    /// Current source, mid-episode: name + parsed quality.
    /// Switching to a different stream needs the stream list
    /// (the player is handed one stream), so the menu states
    /// that plainly instead of pretending to switch in place.
    private var sourceMenu: some View {
        let info = StreamParser.parse(request.stream)
        let quality = [info.qualityLabel,
                       info.hdr.isHDR ? info.hdr.label : ""]
            .filter { !$0.isEmpty }.joined(separator: " ")
        return Menu {
            Text(request.stream.displayName)
            if !quality.isEmpty || !info.codecLabel.isEmpty {
                Text([quality, info.codecLabel, info.audioLabel]
                    .filter { !$0.isEmpty }
                    .joined(separator: " • "))
            }
            Divider()
            Text(store.tr(
                "المصدر الحالي — التبديل لمصدر آخر من قائمة الروابط",
                "Current source — switch from the stream list"))
        } label: {
            belowBarPill(
                quality.isEmpty
                    ? store.tr("المصدر", "Source")
                    : store.tr("المصدر • \(quality)",
                               "Source • \(quality)"),
                symbol: "square.stack.3d.up.fill")
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(
            cornerRadius: 999, scale: 1.06))
        .focused($focusedControl, equals: 10)
        .accessibilityLabel(store.tr(
            "المصدر الحالي", "Current source"))
    }

    /// Compact pill label: language + codec when known.
    private func shortTrackLabel(_ tracks: [TrackInfo],
                                 activeID: Int?,
                                 fallback: String) -> String {
        guard let activeID,
              let track = tracks.first(where: { $0.id == activeID })
        else { return fallback }
        let parts = [track.language, track.codec]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        if !parts.isEmpty {
            return fallback + " • " + parts.joined(separator: " ")
        }
        return trackLabel(tracks, activeID: activeID,
                          fallback: fallback)
    }

    private func transportButton(
        symbol: String, focus: Int, label: String,
        enabled: Bool = true,
        action: @escaping () -> Void) -> some View {
        Button {
            onInteraction()
            action()
        } label: {
            Image(systemName: symbol)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .focused($focusedControl, equals: focus)
        .accessibilityLabel(label)
    }

    // MARK: Transport helpers

    /// One scrub press. Presses accumulate into a preview
    /// target instead of seeking the engine every time; the
    /// step accelerates with press cadence (rapid repeats
    /// ×2/×4/×8) and the bubble glides with an animation
    /// matched to that cadence, thumbnails coalescing to the
    /// latest target (see SeekThumbnailProvider). The real
    /// seek commits after ~0.85 s without a press, or on
    /// Select / play-pause.
    private func scrub(by baseStep: Double) {
        onInteraction()
        guard duration.isFinite, duration > 0,
              baseStep.isFinite, currentTime.isFinite
        else { return }
        let now = Date()
        let direction: Double = baseStep >= 0 ? 1 : -1
        let interval = now.timeIntervalSince(lastScrubPressAt)
        if scrubTarget != nil, direction == scrubDirection,
           interval < 0.85 {
            scrubRepeatCount += 1
        } else {
            scrubRepeatCount = 0
            if scrubTarget == nil { scrubStartTime = currentTime }
        }
        scrubDirection = direction
        lastScrubPressAt = now
        let multiplier: Double = scrubRepeatCount >= 7 ? 8
            : scrubRepeatCount >= 4 ? 4
            : scrubRepeatCount >= 2 ? 2 : 1
        let step = min(abs(baseStep) * multiplier, 240)
        let base = scrubTarget ?? currentTime
        let target = min(max(base + direction * step, 0),
                         max(duration - 1, 0))
        scrubGeneration += 1
        // Glide duration follows press cadence: fast presses,
        // fast glide; a lone press settles gently.
        withAnimation(.easeOut(
            duration: min(max(interval, 0.12), 0.32))) {
            scrubTarget = target
        }
        thumbnailProvider.request(
            time: target,
            tolerance: 3,
            direction: direction, step: step)
        scrubCommitTask?.cancel()
        let generation = scrubGeneration
        scrubCommitTask = Task {
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled,
                  generation == scrubGeneration else { return }
            commitScrub()
        }
    }

    /// Commit the preview target to the engine. The bubble
    /// stays up until the seek lands, so the bar never snaps
    /// back to the pre-scrub position in between.
    private func commitScrub() {
        guard let target = scrubTarget, let engine else { return }
        scrubCommitTask?.cancel()
        scrubCommitTask = nil
        // Ordinary scrubs teach nothing about skip segments:
        // seeking past a boring scene is not a recap/intro/
        // outro mark (that inference poisoned the marks).
        scrubGeneration += 1
        let generation = scrubGeneration
        seekTask?.cancel()
        seekTask = Task {
            // A hung seek must not pin the preview bubble
            // forever: race it against a 20 s deadline, then
            // drop the preview (the stall watchdog handles a
            // truly wedged engine from there).
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await engine.seek(to: target) }
                group.addTask {
                    try? await Task.sleep(
                        nanoseconds: 20_000_000_000)
                }
                _ = await group.next()
                group.cancelAll()
            }
            guard generation == scrubGeneration else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                scrubTarget = nil
            }
            thumbnailProvider.cancel()
        }
    }

    private func cancelScrub() {
        scrubCommitTask?.cancel()
        scrubCommitTask = nil
        scrubGeneration += 1
        scrubTarget = nil
        thumbnailProvider.cancel()
    }

    private func trackLabel(_ tracks: [TrackInfo], activeID: Int?,
                            fallback: String) -> String {
        guard let activeID,
              let track = tracks.first(where: { $0.id == activeID }) else {
            return fallback
        }
        let parts = [track.name, track.language, track.codec]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? fallback : parts.joined(separator: " · ")
    }

    private func publishStats() {
        let info = StreamParser.parse(request.stream)
        var stats = PlaybackStats()
        if let bitrate = info.bitrateMbps,
           bitrate.isFinite, bitrate > 0 {
            stats.bitrateMbps = bitrate
            stats.bitrateIsEstimate = true
        } else if let sizeGB = info.sizeGB, sizeGB.isFinite,
           sizeGB > 0, duration > 0 {
            stats.bitrateMbps = sizeGB * 8192 / duration
            stats.bitrateIsEstimate = true
        }
        // Parsed from the stream title, not measured output.
        stats.resolutionLabel = info.qualityLabel.isEmpty
            ? "" : info.qualityLabel + " (source)" 
        let audioCodec = audioTracks
            .first { $0.id == activeAudioID }?.codec ?? ""
        stats.codecLabel = [
            info.codecLabel.isEmpty ? "" : info.codecLabel + " (source)",
            audioCodec]
            .filter { !$0.isEmpty }.joined(separator: " + ")
        // HDR10+ metadata is stripped (C2 has no HDR10+), so
        // presentation is HDR10 — say so, not "HDR10+".
        stats.hdrLabel = videoFormatLabel == "HDR10+"
            ? "HDR10+ → HDR10" : videoFormatLabel
        // FEL handling actually in effect: curve fold into the
        // 8.1 RPU on the native route (DolbyVisionFelCurves),
        // which recovers the FEL brightness effect per scene
        // while Apple's licensed DV decoder does per-pixel work.
        if videoFormatLabel == "Dolby Vision" {
            // FEL fold only exists for Profile 7; P5/P8.1 have
            // no FEL to fold, and a non-DV panel setting means
            // DV presentation is not claimed either.
            let profile = info.dvProfileLabel
            let isP7 = profile.contains("7")
                || profile.lowercased().contains("fel")
            if !store.settings.panelPresentsDolbyVision {
                stats.dvDetailLabel = store.tr(
                    "لوحة بدون Dolby Vision في الإعدادات",
                    "Panel DV off in settings")
            } else if isP7 {
                stats.dvDetailLabel = "\(profile) — "
                    + store.tr("طي منحنى FEL", "FEL curve fold")
            } else {
                stats.dvDetailLabel = profile.isEmpty
                    ? store.tr("البروفايل غير معروف من المصدر",
                               "Profile unknown from source")
                    : profile
            }
        }
        // bufferedPosition is on the playback timeline (the
        // progress bar divides it by duration), so buffer
        // ahead is measured from currentTime — sourceTime is
        // source PTS, which can be offset by hours and made
        // this read 0 or a huge span. Unknown before load.
        stats.bufferSeconds = duration > 0
            && bufferedPosition.isFinite
            && currentTime.isFinite
            ? min(max(0, bufferedPosition - currentTime),
                  duration) : nil
        // AetherEngine does not publish dropped-frame counts to the
        // host; the overlay shows — rather than inventing a number.
        stats.droppedFrames = nil
        onStats(stats)
    }

    private static func formatLabel(_ format: VideoFormat) -> String {
        switch String(describing: format).lowercased() {
        case let value where value.contains("dolby"): return "Dolby Vision"
        case let value where value.contains("hdr10plus"): return "HDR10+"
        case let value where value.contains("hdr"): return "HDR10"
        case let value where value.contains("hlg"): return "HLG"
        default: return ""
        }
    }

    private static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        let total = Int(min(seconds, 12 * 3600))
        return String(format: "%d:%02d:%02d",
                      total / 3600, (total % 3600) / 60, total % 60)
    }
}
