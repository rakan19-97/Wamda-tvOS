import Foundation
import UIKit
import ImageIO

// MARK: - Artwork quality (up to 4K) + downsampling cache
//
// Honest note: actual artwork resolution depends on what the add-on
// provides. The quality setting rewrites known CDN size segments to
// request a larger variant when the source offers one:
// - TMDB (image.tmdb.org/t/p/<size>/…): normal w500/w780,
//   high w780/w1280, 4K original/original (poster/backdrop).
// - Metahub (images.metahub.space/poster/<size>/…): medium/large/large
//   (large is the biggest Metahub serves).
// - Generic "/w<digits>/" or "/original/" path segments are rewritten
//   the same way when they look like an image-size segment.
// Anything unrecognised is passed through unchanged.
//
// Images are decoded at display size (ImageIO thumbnail) and kept in
// an NSCache, so requesting original/4K artwork does not blow up
// tvOS memory: the full-size file is downloaded once, downsampled
// to the tile, and only the small bitmap is retained.

enum ArtworkKind {
    case poster, backdrop
}

enum ArtworkURL {
    static func upgraded(_ urlString: String?,
                         quality: PosterQuality,
                         kind: ArtworkKind) -> String? {
        guard let urlString, !urlString.isEmpty else { return urlString }
        var result = urlString

        if result.contains("image.tmdb.org") {
            let target: String
            switch (quality, kind) {
            case (.normal, .poster): target = "w500"
            case (.normal, .backdrop): target = "w780"
            case (.high, .poster): target = "w780"
            case (.high, .backdrop): target = "w1280"
            case (.uhd4k, _): target = "original"
            }
            result = replaceSegment(
                in: result,
                pattern: #"/t/p/(w\d+|h\d+|original)/"#,
                with: "/t/p/\(target)/")
            return result
        }

        if result.contains("metahub.space") {
            let target = quality == .normal ? "medium" : "large"
            result = replaceSegment(
                in: result,
                pattern: #"/(poster|background)/(small|medium|large)/"#,
                with: "/$1/\(target)/")
            return result
        }

        // Generic size segment, e.g. …/w500/… or …/original/…
        let genericTarget: String
        switch (quality, kind) {
        case (.normal, .poster): genericTarget = "w500"
        case (.normal, .backdrop): genericTarget = "w780"
        case (.high, .poster): genericTarget = "w780"
        case (.high, .backdrop): genericTarget = "w1280"
        case (.uhd4k, _): genericTarget = "original"
        }
        result = replaceSegment(
            in: result,
            pattern: #"/(w\d{3,4}|original)/"#,
            with: "/\(genericTarget)/")
        return result
    }

    private static func replaceSegment(in text: String,
                                       pattern: String,
                                       with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern)
        else { return text }
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: replacement)
    }
}

/// Downsampling image cache: decode at (roughly) display size.
final class ArtworkImageCache {
    static let shared = ArtworkImageCache()
    private let cache = NSCache<NSString, UIImage>()
    private let session: URLSession

    private init() {
        cache.countLimit = 240
        // ~96 MB of decoded bitmaps, plenty for poster rows on tvOS.
        cache.totalCostLimit = 96 * 1024 * 1024
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(
            memoryCapacity: 32 * 1024 * 1024,
            diskCapacity: 256 * 1024 * 1024)
        session = URLSession(configuration: config)
    }

    /// Loads an image downsampled so its longest side is about
    /// `maxPixelSize` (display points × 2 for tvOS rendering).
    func image(urlString: String, maxPixelSize: CGFloat) async -> UIImage? {
        let bucket = Int(maxPixelSize / 200) * 200
        let key = "\(urlString)|\(bucket)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let url = URL(string: urlString) else { return nil }
        do {
            let (data, _) = try await session.data(from: url)
            guard let image = Self.downsample(
                data: data, maxPixelSize: max(maxPixelSize, 200))
            else { return nil }
            let cost = Int(image.size.width * image.size.height * 4)
            cache.setObject(image, forKey: key, cost: cost)
            return image
        } catch {
            return nil
        }
    }

    static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(
            data as CFData, options as CFDictionary) else { return nil }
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
