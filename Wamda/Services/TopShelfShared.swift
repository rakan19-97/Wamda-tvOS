import Foundation

// MARK: - Top Shelf shared data (app + Top Shelf extension)
//
// This file is compiled into BOTH the app target and the
// WamdaTopShelf extension target. The app publishes continue-watching
// items as JSON into the App Group container; the extension reads
// them and renders the tvOS Top Shelf. Selecting an item deep-links
// back into the app via wamda://title/<type>/<metaID>.
//
// Signing caveat: App Groups require the
// com.apple.security.application-groups entitlement on both the app
// and the extension, with a group id the signing certificate's
// provisioning profile allows. Signulous re-signing may strip or
// reject app-group entitlements depending on the certificate; if the
// group container is unavailable the app simply skips publishing and
// the Top Shelf stays empty — playback is unaffected. See SPEC.md.

enum TopShelfShared {
    static let appGroupID = "group.com.rakan.wamda"
    static let fileName = "topshelf-continue.json"
    static let defaultsKey = "wamda.topshelf.continue"

    /// Hard cap rendered on the shelf; also bounds the payload.
    static let maxItems = 12
    /// Continue items older than this are stale shelf clutter
    /// (the app may not have been opened for months).
    static let maxAgeSeconds: Double = 60 * 24 * 60 * 60
    /// Payload bounds: the shelf needs a few KB; anything
    /// larger is corrupt/hostile and is never read into memory
    /// whole or handed to tvOS.
    static let maxPayloadBytes = 256_000
    static let maxNameLength = 200
    static let maxMetaIDLength = 200
    static let maxPosterLength = 2_048

    struct Item: Codable, Identifiable, Hashable {
        var metaID: String
        var type: String
        var name: String
        var poster: String?
        var progress: Double
        var updatedAt: Double
        /// Type is part of identity: tmdb:123 the movie and
        /// tmdb:123 the series are different titles, and several
        /// episodes of one show must collapse to one shelf entry
        /// instead of duplicate TVTopShelf identifiers.
        var id: String { "\(type)|\(metaID)" }

        var deepLinkURL: URL? {
            // Encode everything outside the unreserved set plus
            // ":" (tmdb:123 must survive). The old .urlPathAllowed
            // left "/" and "?" raw, so a metaID containing them
            // produced a link that parsed as a different title.
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~:")
            guard let encodedID = metaID.addingPercentEncoding(
                    withAllowedCharacters: allowed),
                  let encodedType = type.addingPercentEncoding(
                    withAllowedCharacters: allowed),
                  !encodedID.isEmpty, !encodedType.isEmpty
            else { return nil }
            return URL(
                string: "wamda://title/\(encodedType)/\(encodedID)")
        }
    }

    /// Timestamped wrapper so the file copy and the defaults
    /// copy can be compared: the old loader always preferred
    /// the file, so a failed file write left the shelf showing
    /// the previous profile's items forever while defaults held
    /// the fresh list. Legacy bare-array payloads still decode
    /// (publishedAt falls back to the newest item).
    private struct Envelope: Codable {
        var publishedAt: Double
        var items: [Item]
    }

    private static var containerURL: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// Validate, de-duplicate (newest episode per title wins),
    /// drop stale/finished entries, sort newest-first, cap.
    /// Applied on BOTH publish and load, so a payload written
    /// by an older build is cleaned up by the extension too.
    static func sanitized(_ items: [Item],
                          now: Double = Date()
                              .timeIntervalSince1970) -> [Item] {
        var newestByID: [String: Item] = [:]
        for var item in items {
            item.metaID = item.metaID.trimmingCharacters(
                in: .whitespacesAndNewlines)
            item.type = item.type.trimmingCharacters(
                in: .whitespacesAndNewlines)
            item.name = item.name.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !item.metaID.isEmpty,
                  item.metaID.count <= maxMetaIDLength,
                  !item.metaID.contains(where: {
                      $0.isWhitespace || $0.isNewline
                  }),
                  item.type == "movie" || item.type == "series",
                  item.progress.isFinite,
                  item.progress > 0, item.progress < 0.95,
                  item.updatedAt.isFinite,
                  item.updatedAt > 0,
                  item.updatedAt <= now + 24 * 60 * 60,
                  now - item.updatedAt <= maxAgeSeconds
            else { continue }
            item.name = String(item.name.prefix(maxNameLength))
            if item.name.isEmpty { item.name = item.metaID }
            if let poster = item.poster {
                // Poster URLs go straight to tvOS image
                // loading: http(s) with a host, no embedded
                // credentials, bounded length.
                let components = URLComponents(string: poster)
                let scheme = components?.scheme?.lowercased()
                if poster.count > maxPosterLength
                    || (scheme != "https" && scheme != "http")
                    || components?.host?.isEmpty != false
                    || components?.user != nil
                    || components?.password != nil {
                    item.poster = nil
                }
            }
            if let existing = newestByID[item.id],
               existing.updatedAt >= item.updatedAt {
                continue
            }
            newestByID[item.id] = item
        }
        return Array(newestByID.values
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(maxItems))
    }

    /// App side: publish the current continue-watching items.
    /// Publishing an empty list CLEARS both stores, so finishing
    /// or deleting the last item (or switching to a profile with
    /// nothing in progress) never leaves stale shelf entries.
    /// No-op only when neither store is available (signing).
    static func publish(items: [Item]) {
        let clean = sanitized(items)
        let envelope = Envelope(
            publishedAt: Date().timeIntervalSince1970,
            items: clean)
        guard let data = try? JSONEncoder().encode(envelope),
              data.count <= maxPayloadBytes
        else { return }
        if clean.isEmpty {
            // Explicit clear: remove both copies rather than
            // leaving an empty envelope racing a stale one.
            // (A fresh empty envelope is still written below
            // when a store cannot be removed, so the newest
            // copy says "empty" either way.)
            if let container = containerURL {
                try? FileManager.default.removeItem(
                    at: container
                        .appendingPathComponent(fileName))
            }
            UserDefaults(suiteName: appGroupID)?
                .removeObject(forKey: defaultsKey)
        }
        if let container = containerURL {
            let url = container.appendingPathComponent(fileName)
            do {
                try data.write(to: url, options: [.atomic])
            } catch {
                // Defaults copy below still carries the payload.
            }
            if (try? Data(contentsOf: url)) != data,
               FileManager.default.fileExists(atPath: url.path) {
                // Unverified file copy must not shadow the
                // defaults copy with a newer timestamp.
                try? FileManager.default.removeItem(at: url)
            }
        }
        // Defaults fallback inside the group suite (same caveat).
        // Written with the identical bytes/timestamp so whichever
        // copy the extension can read is equally fresh.
        UserDefaults(suiteName: appGroupID)?
            .set(data, forKey: defaultsKey)
    }

    /// Per-entry tolerant item list: one malformed entry in a
    /// payload written by another build must not blank the
    /// whole shelf. (LossyArray lives in the app target's
    /// models; the extension cannot see it, so it is
    /// reimplemented here.)
    private struct LossyItems: Decodable {
        var items: [Item]
        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            var result: [Item] = []
            while !container.isAtEnd {
                if let item = try container
                    .decode(Failable.self).value {
                    result.append(item)
                }
                if result.count > maxItems * 4 { break }
            }
            items = result
        }
        private struct Failable: Decodable {
            var value: Item?
            init(from decoder: Decoder) throws {
                value = try? Item(from: decoder)
            }
        }
    }

    private struct LossyEnvelope: Decodable {
        var publishedAt: Double
        var items: [Item]
        enum CodingKeys: String, CodingKey {
            case publishedAt, items
        }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(
                keyedBy: CodingKeys.self)
            publishedAt = (try? container.decode(
                Double.self, forKey: .publishedAt)) ?? 0
            items = (try? container.decode(
                LossyItems.self, forKey: .items))?.items ?? []
        }
    }

    private static func decode(_ data: Data?) -> Envelope? {
        guard let data, !data.isEmpty,
              data.count <= maxPayloadBytes else { return nil }
        // A publishedAt absurdly in the future would win the
        // newest-copy comparison forever; clamp it.
        let ceiling = Date().timeIntervalSince1970 + 3_600
        func clamped(_ value: Double) -> Double {
            value.isFinite ? min(max(value, 0), ceiling) : 0
        }
        if let envelope = try? JSONDecoder().decode(
            LossyEnvelope.self, from: data) {
            return Envelope(
                publishedAt: clamped(envelope.publishedAt),
                items: envelope.items)
        }
        if let legacy = try? JSONDecoder().decode(
            LossyItems.self, from: data) {
            return Envelope(
                publishedAt: clamped(
                    legacy.items.map { $0.updatedAt }.max() ?? 0),
                items: legacy.items)
        }
        return nil
    }

    /// Extension side: read what the app last published. When
    /// both stores hold a copy, the NEWEST one wins — a stale
    /// file must not shadow a fresh defaults payload (or the
    /// reverse after a defaults write failure).
    static func loadItems() -> [Item] {
        var candidates: [Envelope] = []
        if let container = containerURL {
            let url = container.appendingPathComponent(fileName)
            // Size-check before reading: never load an
            // unbounded file in the extension process.
            let size = (try? FileManager.default
                .attributesOfItem(atPath: url.path))?[.size]
                as? NSNumber
            if let size, size.intValue <= maxPayloadBytes,
               let envelope = decode(try? Data(contentsOf: url)) {
                candidates.append(envelope)
            }
        }
        if let envelope = decode(
            UserDefaults(suiteName: appGroupID)?
                .data(forKey: defaultsKey)) {
            candidates.append(envelope)
        }
        guard let newest = candidates.max(
            by: { $0.publishedAt < $1.publishedAt })
        else { return [] }
        return sanitized(newest.items)
    }
}
