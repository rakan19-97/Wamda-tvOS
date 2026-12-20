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

    struct Item: Codable, Identifiable, Hashable {
        var metaID: String
        var type: String
        var name: String
        var poster: String?
        var progress: Double
        var updatedAt: Double
        var id: String { metaID }

        var deepLinkURL: URL? {
            let encoded = metaID.addingPercentEncoding(
                withAllowedCharacters: .urlPathAllowed) ?? metaID
            return URL(string: "wamda://title/\(type)/\(encoded)")
        }
    }

    private static var containerURL: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// App side: publish the current continue-watching items.
    /// No-op when the App Group container is unavailable (signing).
    static func publish(items: [Item]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        if let container = containerURL {
            try? data.write(
                to: container.appendingPathComponent(fileName),
                options: [.atomic])
        }
        // Defaults fallback inside the group suite (same caveat).
        UserDefaults(suiteName: appGroupID)?
            .set(data, forKey: defaultsKey)
    }

    /// Extension side: read what the app last published.
    static func loadItems() -> [Item] {
        if let container = containerURL,
           let data = try? Data(contentsOf:
                container.appendingPathComponent(fileName)),
           let items = try? JSONDecoder().decode([Item].self, from: data) {
            return items
        }
        if let data = UserDefaults(suiteName: appGroupID)?
            .data(forKey: defaultsKey),
           let items = try? JSONDecoder().decode([Item].self, from: data) {
            return items
        }
        return []
    }
}
