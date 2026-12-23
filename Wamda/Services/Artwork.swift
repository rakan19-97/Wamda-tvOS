import Foundation
import UIKit
import ImageIO
import CryptoKit

// MARK: - Artwork quality (up to 4K) + downsampling cache
//
// Honest note: actual artwork resolution depends on what the add-on
// provides. The quality setting rewrites known CDN size segments to
// request a larger variant when the source offers one:
// - TMDB (image.tmdb.org/t/p/<size>/…): normal w500/w780,
//   high w780/w1280, 4K original/original (poster/backdrop).
// - Metahub (images.metahub.space/poster/<size>/…): medium/large/large
//   (large is the biggest Metahub serves).
// - TMDB crop sizes (w500_and_h282_face, episode stills) too.
// - Amazon _SX300_ tokens, Google =w500 suffixes, YouTube
//   hqdefault thumbnails, and ?width= query sizing are bumped.
// - Generic "/w<digits>/" or "/original/" path segments are rewritten
//   the same way when they look like an image-size segment.
// Anything unrecognised is passed through unchanged.
//
// Images are decoded at display size (ImageIO thumbnail) and kept in
// an NSCache, so requesting original/4K artwork does not blow up
// tvOS memory: the full-size file is downloaded once, downsampled
// to the tile, and only the small bitmap is retained.
//
// Perf (Discover freeze fix):
// - Regexes are compiled once, not per poster.
// - Identical in-flight requests are de-duplicated (a row of the
//   same catalog no longer downloads the same poster N times).
// - Download + ImageIO decode run off the main actor.
// - Recently-failed URLs are negatively cached for a few minutes so
//   scrolling past a broken poster does not refetch it every pass.
// - Cache keys use a coarse size bucket, so near-identical display
//   sizes share one decoded bitmap.

enum ArtworkKind: Sendable {
    case poster, backdrop
}

enum ArtworkURL {
    // Also matches TMDB crop sizes used for episode stills, e.g.
    // /t/p/w500_and_h282_face/… and /t/p/w227_and_h127_bestv2/… —
    // the old pattern missed those, so stills stayed low-res.
    nonisolated(unsafe) private static let tmdbRegex = try? NSRegularExpression(
        pattern: #"/t/p/(w\d+|h\d+|original|w\d+_and_h\d+[a-z0-9_]*)/"#)
    /// Amazon image sizing tokens: _SX300_ / _SY450_ / _UX182_ …
    nonisolated(unsafe) private static let amazonRegex = try? NSRegularExpression(
        pattern: #"_(SX|SY|UX|UY)\d+_"#)
    /// Google-hosted sizing suffix: =w500-h750 / =s500 …
    nonisolated(unsafe) private static let googleRegex = try? NSRegularExpression(
        pattern: #"=[wsh]\d+(-[a-z0-9-]+)?$"#)
    /// Query-param sizing: ?width=300 / &w=300 …
    nonisolated(unsafe) private static let querySizeRegex = try? NSRegularExpression(
        pattern: #"([?&](?:width|w)=)\d+"#)
    nonisolated(unsafe) private static let metahubRegex = try? NSRegularExpression(
        pattern: #"/(poster|background)/(small|medium|large)/"#)
    // Generic /wNNN/ segment only — never "original": on an
    // unknown host the w500 variant of an /original/ file may
    // not exist, and rewriting it 404s a working poster.
    nonisolated(unsafe) private static let genericRegex = try? NSRegularExpression(
        pattern: #"/w\d{3,4}/(?=[^/]+\.(?:jpg|jpeg|png|webp))"#,
        options: [.caseInsensitive])

    static func upgraded(_ urlString: String?,
                         quality: PosterQuality,
                         kind: ArtworkKind) -> String? {
        guard let urlString, !urlString.isEmpty else { return urlString }
        var result = urlString
        // Dispatch on the actual HOST, not a substring: a URL
        // merely containing "image.tmdb.org" in its path/query
        // (or as a subdomain of another host) must not get
        // TMDB sizing rewritten into it. Non-http(s) artwork
        // is passed through untouched; the loader rejects it.
        let host = URL(string: result)?.host?.lowercased() ?? ""
        func hostIs(_ domain: String) -> Bool {
            host == domain || host.hasSuffix("." + domain)
        }

        if hostIs("image.tmdb.org") {
            let target: String
            switch (quality, kind) {
            case (.normal, .poster): target = "w500"
            case (.normal, .backdrop): target = "w780"
            case (.high, .poster): target = "w780"
            case (.high, .backdrop): target = "w1280"
            case (.uhd4k, _): target = "original"
            }
            result = replaceSegment(
                in: result, regex: tmdbRegex,
                with: "/t/p/\(target)/")
            return result
        }

        if hostIs("metahub.space") {
            let target = quality == .normal ? "medium" : "large"
            result = replaceSegment(
                in: result, regex: metahubRegex,
                with: "/$1/\(target)/")
            return result
        }

        // YouTube thumbnails: hqdefault (480px) -> maxresdefault.
        if hostIs("ytimg.com") {
            for name in ["hqdefault", "mqdefault", "sddefault",
                         "default"] where quality != .normal {
                result = result.replacingOccurrences(
                    of: "/\(name).jpg", with: "/maxresdefault.jpg")
            }
            return result
        }

        // Amazon (m.media-amazon.com): bump the sizing token.
        if hostIs("media-amazon.com") {
            let px = quality == .uhd4k ? 2000
                : (quality == .high ? 1280 : 500)
            result = replaceSegment(
                in: result, regex: amazonRegex,
                with: "_SX\(px)_")
            return result
        }

        // Google-hosted (lh3.googleusercontent.com etc.): =w… suffix.
        if hostIs("googleusercontent.com") {
            let px = quality == .uhd4k ? 2000
                : (quality == .high ? 1280 : 500)
            result = replaceSegment(
                in: result, regex: googleRegex,
                with: "=w\(px)")
            return result
        }

        // Query-param sizing (?width=300): request a larger width.
        if result.contains("?width=") || result.contains("&width=")
            || result.contains("?w=") || result.contains("&w=") {
            let px = quality == .uhd4k
                ? (kind == .backdrop ? 2560 : 1280)
                : (quality == .high ? 1280 : 500)
            result = replaceSegment(
                in: result, regex: querySizeRegex,
                with: "$1\(px)")
            return result
        }

        // Generic size segment, e.g. …/w500/… or …/original/…
        let genericTarget: String
        switch (quality, kind) {
        case (.normal, .poster): genericTarget = "w500"
        case (.normal, .backdrop): genericTarget = "w780"
        case (.high, .poster): genericTarget = "w780"
        case (.high, .backdrop): genericTarget = "w1280"
        // Unknown host: "original" may not exist as a variant;
        // w1280 is the largest commonly-served size.
        case (.uhd4k, _): genericTarget = "w1280"
        }
        result = replaceSegment(
            in: result, regex: genericRegex,
            with: "/\(genericTarget)/")
        return result
    }

    private static func replaceSegment(in text: String,
                                       regex: NSRegularExpression?,
                                       with replacement: String) -> String {
        guard let regex else { return text }
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: replacement)
    }
}

/// Downsampling image cache: decode at (roughly) display size.
final class ArtworkImageCache: @unchecked Sendable {
    static let shared = ArtworkImageCache()
    private let cache = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let lock = NSLock()
    /// In-flight downloads by cache key (de-duplication).
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    /// Recently failed URLs -> failure time (negative cache).
    private var failures: [String: Date] = [:]
    private static let failureTTL: TimeInterval = 5 * 60
    /// Hard cap on one artwork download (4K originals are a
    /// few MB; anything past this is not a poster).
    private static let maxDownloadBytes = 24 * 1024 * 1024
    /// Disk entries expire: artwork URLs are not immutable
    /// (a poster can be replaced at the same URL), and the
    /// mtime touch on hit previously kept entries forever.
    private static let diskTTL: TimeInterval = 30 * 24 * 3600
    /// Bounded fetch concurrency across ALL hosts (the
    /// per-host connection cap does not bound total tasks).
    private static let maxConcurrentFetches = 12
    private var activeFetches = 0
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []

    /// On-disk layer (items 20/35): original bytes in
    /// Caches/WamdaArtwork keyed by SHA-256 of the URL, capped at
    /// 256 MB with oldest-first pruning. Revisiting a row after
    /// relaunch decodes from disk instead of refetching; the
    /// URLCache alone was opaque and evicted unpredictably.
    private static let diskCapBytes: Int64 = 192 * 1024 * 1024
    private let diskQueue = DispatchQueue(
        label: "wamda.artwork.disk", qos: .utility)
    private var writesSincePrune = 0

    private static var diskDirectory: URL? {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = caches.appendingPathComponent(
            "WamdaArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func diskURL(for urlString: String) -> URL? {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return diskDirectory?.appendingPathComponent(name)
    }

    private init() {
        cache.countLimit = 220
        // ~56 MB of decoded bitmaps: rows stay warm without
        // pressuring tvOS memory alongside the player.
        cache.totalCostLimit = 56 * 1024 * 1024
        let config = URLSessionConfiguration.default
        // No URLCache disk layer: WamdaArtwork already keeps
        // originals on disk (256 MB cap) — the URLCache copy
        // doubled disk + memory for the same bytes.
        config.urlCache = URLCache(
            memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0)
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 6
        session = URLSession(configuration: config)
    }

    /// Coarse size bucket: display sizes within 200px share a bitmap.
    private static func bucket(for maxPixelSize: CGFloat) -> Int {
        // Clamp both ends: an unbounded maxPixelSize (bad
        // layout math) must not decode a gigapixel bitmap.
        min(3840, max(200,
            Int((maxPixelSize / 200).rounded(.up)) * 200))
    }

    private static func key(urlString: String,
                            maxPixelSize: CGFloat) -> String {
        "\(urlString)|\(bucket(for: maxPixelSize))"
    }

    /// Synchronous cache hit (no network, no decode) so scrolling
    /// cells render artwork immediately instead of flashing.
    func cachedImage(urlString: String,
                     maxPixelSize: CGFloat) -> UIImage? {
        cache.object(forKey: Self.key(urlString: urlString,
                                      maxPixelSize: maxPixelSize)
            as NSString)
    }

    /// Loads an image downsampled so its longest side is about
    /// `maxPixelSize` (display points × 2 for tvOS rendering).
    func image(urlString: String, maxPixelSize: CGFloat) async -> UIImage? {
        let key = Self.key(urlString: urlString,
                           maxPixelSize: maxPixelSize)
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }
        // NSLock.lock()/unlock() are unavailable from async contexts
        // (noasync); withLock is the async-safe scoped form (tvOS 16+).
        // The lock is never held across an await.
        enum Lookup {
            case existing(Task<UIImage?, Never>)
            case recentlyFailed
            case started(Task<UIImage?, Never>)
        }
        let bucket = Self.bucket(for: maxPixelSize)
        let lookup: Lookup = lock.withLock {
            if let existing = inFlight[key] {
                return .existing(existing)
            }
            if let failedAt = failures[urlString],
               Date().timeIntervalSince(failedAt) < Self.failureTTL {
                return .recentlyFailed
            }
            let task = Task.detached(priority: .userInitiated) { [self] in
                await self.fetch(urlString: urlString,
                                 maxPixelSize: CGFloat(bucket))
            }
            inFlight[key] = task
            return .started(task)
        }
        let task: Task<UIImage?, Never>
        switch lookup {
        case .existing(let existing):
            return await existing.value
        case .recentlyFailed:
            return nil
        case .started(let started):
            task = started
        }

        let image = await task.value
        lock.withLock {
            inFlight.removeValue(forKey: key)
            if let image {
                let cost = Int(image.size.width * image.size.height * 4)
                cache.setObject(image, forKey: key as NSString, cost: cost)
                failures.removeValue(forKey: urlString)
            } else {
                if failures.count > 400 {
                    let cutoff = Date().addingTimeInterval(
                        -Self.failureTTL)
                    failures = failures.filter { $0.value > cutoff }
                    if failures.count > 400 {
                        // Still full of fresh failures: drop
                        // the oldest half, keep the rest.
                        let sorted = failures.sorted {
                            $0.value < $1.value
                        }
                        failures = Dictionary(
                            uniqueKeysWithValues:
                                sorted.suffix(200).map {
                                    ($0.key, $0.value)
                                })
                    }
                }
                failures[urlString] = Date()
            }
        }
        return image
    }

    /// Disk -> network + decode, always off the main actor,
    /// through the concurrency gate.
    private func fetch(urlString: String,
                       maxPixelSize: CGFloat) async -> UIImage? {
        await acquireFetchSlot()
        let image = await fetchUnbounded(urlString: urlString,
                                         maxPixelSize: maxPixelSize)
        releaseFetchSlot()
        return image
    }

    private func acquireFetchSlot() async {
        await withCheckedContinuation { continuation in
            var granted = false
            lock.withLock {
                if activeFetches < Self.maxConcurrentFetches {
                    activeFetches += 1
                    granted = true
                } else {
                    fetchWaiters.append(continuation)
                }
            }
            if granted { continuation.resume() }
        }
    }

    private func releaseFetchSlot() {
        var next: CheckedContinuation<Void, Never>?
        lock.withLock {
            if fetchWaiters.isEmpty {
                activeFetches = max(0, activeFetches - 1)
            } else {
                // Hand the slot straight to the next waiter;
                // activeFetches is unchanged.
                next = fetchWaiters.removeFirst()
            }
        }
        next?.resume()
    }

    private func fetchUnbounded(urlString: String,
                                maxPixelSize: CGFloat)
        async -> UIImage? {
        if Task.isCancelled { return nil }
        if let file = Self.diskURL(for: urlString) {
            let values = try? file.resourceValues(forKeys: [
                .fileSizeKey, .creationDateKey])
            let size = values?.fileSize ?? 0
            let age = values?.creationDate.map {
                Date().timeIntervalSince($0)
            } ?? .infinity
            if size > 0, size <= Self.maxDownloadBytes,
               age < Self.diskTTL,
               let data = try? Data(contentsOf: file),
               !data.isEmpty,
               let image = Self.downsample(
                   data: data, maxPixelSize: maxPixelSize) {
                // Touch mtime so pruning keeps recently used
                // artwork (creation date still drives expiry).
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()],
                    ofItemAtPath: file.path)
                return image
            }
            if size > 0 {
                // Expired, oversize or undecodable: drop it so
                // it cannot shadow the network copy forever.
                try? FileManager.default.removeItem(at: file)
            }
        }
        // Scheme validation: artwork is http(s) with a host.
        // file:/data: URLs from add-on metadata must never be
        // read by the image loader.
        guard let url = URL(string: urlString
                .trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        do {
            let (data, response) = try await downloadCapped(url)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                return nil
            }
            guard !data.isEmpty,
                  let image = Self.downsample(
                    data: data, maxPixelSize: maxPixelSize)
            else { return nil }
            storeOnDisk(data: data, urlString: urlString)
            return image
        } catch {
            return nil
        }
    }

    /// Streaming download enforcing `maxDownloadBytes` during
    /// transfer (delegate chunks), not after buffering.
    private func downloadCapped(_ url: URL)
        async throws -> (Data, URLResponse) {
        let delegate = ArtworkDownloadDelegate(
            maxBytes: Self.maxDownloadBytes)
        let downloadSession = URLSession(
            configuration: session.configuration,
            delegate: delegate, delegateQueue: nil)
        let task = downloadSession.dataTask(with: url)
        defer { downloadSession.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func storeOnDisk(data: Data, urlString: String) {
        guard data.count <= Self.maxDownloadBytes else { return }
        diskQueue.async { [weak self] in
            guard let file = Self.diskURL(for: urlString) else {
                return
            }
            try? data.write(to: file, options: [.atomic])
            guard let self else { return }
            self.writesSincePrune += 1
            if self.writesSincePrune >= 40 {
                self.writesSincePrune = 0
                Self.pruneDiskCache()
            }
        }
    }

    /// Oldest-first prune down to the cap. Runs on diskQueue.
    private static func pruneDiskCache() {
        guard let dir = diskDirectory,
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [
                    .fileSizeKey, .contentModificationDateKey])
        else { return }
        var entries: [(url: URL, size: Int64, modified: Date)] = []
        var total: Int64 = 0
        for file in files {
            let values = try? file.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            total += size
            entries.append((file, size,
                            values?.contentModificationDate
                                ?? .distantPast))
        }
        // Expired entries go first, cap or no cap. (mtime is
        // the LRU touch; creation-age expiry is enforced on
        // read, this bounds files never read again.)
        let cutoff = Date().addingTimeInterval(-diskTTL)
        for entry in entries where entry.modified < cutoff {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
        guard total > diskCapBytes else { return }
        for entry in entries.sorted(by: { $0.modified < $1.modified })
        where total > diskCapBytes
            && entry.modified >= cutoff {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    /// Warm memory+disk for upcoming rows (hero neighbours, next
    /// catalog row). Fire-and-forget, de-duplicated by `image`.
    func prefetch(urlStrings: [String], maxPixelSize: CGFloat) {
        // Cap + dedupe: prefetch is a hint, not a bulk
        // download queue.
        var seen = Set<String>()
        let capped = urlStrings.filter {
            !$0.isEmpty && seen.insert($0).inserted
        }.prefix(24)
        for urlString in capped {
            Task.detached(priority: .utility) { [weak self] in
                _ = await self?.image(urlString: urlString,
                                      maxPixelSize: maxPixelSize)
            }
        }
    }

    /// Memory-warning purge: decoded bitmaps + in-flight
    /// bookkeeping go, disk originals stay for fast re-decode.
    func purgeMemory() {
        cache.removeAllObjects()
        lock.withLock {
            for task in inFlight.values { task.cancel() }
            inFlight.removeAll()
            failures.removeAll()
        }
    }

    /// Drop memory + disk artwork (Settings cache clear).
    func clearAll() {
        cache.removeAllObjects()
        lock.withLock {
            for task in inFlight.values { task.cancel() }
            inFlight.removeAll()
            failures.removeAll()
        }
        diskQueue.async {
            if let dir = Self.diskDirectory {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(
            data as CFData, options as CFDictionary) else { return nil }
        // Dimension guard before decode: a tiny compressed
        // file can declare gigapixel dimensions (decompression
        // bomb) and thumbnail creation would try to honour it.
        if let properties = CGImageSourceCopyPropertiesAtIndex(
                source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth]
               as? Int,
           let height = properties[kCGImagePropertyPixelHeight]
               as? Int,
           width > 12_000 || height > 12_000
               || width * height > 80_000_000 {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, thumbOptions as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// Delegate for ArtworkImageCache.downloadCapped: accumulates
/// at most `maxBytes`, rejects non-http(s) redirects, resumes
/// the continuation exactly once.
private final class ArtworkDownloadDelegate: NSObject,
    URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private var data = Data()
    private var response: URLResponse?
    private var finished = false
    var continuation: CheckedContinuation<(Data, URLResponse), Error>?

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    private func finish(
        _ result: Result<(Data, URLResponse), Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        lock.unlock()
        continuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        self.response = response
        lock.unlock()
        if response.expectedContentLength > Int64(maxBytes) {
            completionHandler(.cancel)
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive chunk: Data
    ) {
        lock.lock()
        data.append(chunk)
        let overCap = data.count > maxBytes
        lock.unlock()
        if overCap {
            dataTask.cancel()
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        let collected = data
        let response = self.response
        lock.unlock()
        if let error {
            finish(.failure(error))
            return
        }
        guard let response else {
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        finish(.success((collected, response)))
    }
}
