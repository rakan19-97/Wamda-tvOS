import Foundation
import UserNotifications

// MARK: - Upcoming episodes calendar + local notifications
//
// Sources, merged and de-duplicated:
// 1. Trakt calendar (/calendars/my/shows + movies) when connected.
//    Verified against TraktService: `fetchCalendar` sends an
//    authorized GET (Bearer token + trakt-api-key/version headers)
//    to /calendars/my/shows/<yyyy-MM-dd>/<days>?extended=full and
//    parses `first_aired` (shows) / `release_date` (movies) as
//    ISO-8601. Trakt entries carry no poster, so posters are
//    enriched from the user's own list/continue items by meta ID.
// 2. Local: episode release dates from add-on meta for series in
//    the user's library/watchlist/continue-watching (followed
//    shows), fetched with bounded concurrency.
// Window: next 14 days. Notifications are local, opt-in only —
// permission is requested when the user enables the toggle, never
// on launch. tvOS shows local notification alerts while the app is
// installed; there is no notification centre history on tvOS.

struct CalendarEntry: Identifiable, Hashable, Sendable {
    var metaID: String
    var type: String
    var showName: String
    var episodeLabel: String
    var airDate: Date
    var poster: String?
    var source: String          // "Trakt" / "إضافاتك"
    var id: String {
        metaID + "|" + episodeLabel
            + "|\(Int(airDate.timeIntervalSince1970))"
    }
}

/// Calendar load outcome so the UI can show honest Arabic states:
/// not-linked vs Trakt error vs genuinely empty.
struct CalendarLoadResult: Sendable {
    var entries: [CalendarEntry] = []
    var traktConnected = false
    /// Trakt error surfaced by this load (nil when it succeeded or
    /// Trakt is not linked).
    var traktError: String?
    /// Followed local series that were checked via add-ons.
    var localShowsChecked = 0
}

enum CalendarService {
    @MainActor
    static func load(store: AppStore, days: Int = 14) async
        -> CalendarLoadResult {
        let days = min(max(days, 1), 33)
        let now = Date()
        let horizon = now.addingTimeInterval(
            Double(days) * 24 * 3600)
        var result = CalendarLoadResult(
            traktConnected: store.trakt.isConnected)
        var entries: [CalendarEntry] = []

        // Posters Trakt doesn't provide, from the user's own data.
        var posterByID: [String: String] = [:]
        for item in store.myListItems {
            if let poster = item.poster,
               SecretRedactor.isAcceptableWebURL(poster) {
                posterByID[item.metaID] = poster
            }
        }
        for item in store.activeProfile.continueItems {
            if let poster = item.poster,
               SecretRedactor.isAcceptableWebURL(poster),
               posterByID[item.metaID] == nil {
                posterByID[item.metaID] = poster
            }
        }

        // Trakt calendar. Kids isolation: the Trakt account
        // is the adult's — its calendar never shows in a kids
        // profile. Local followed shows are the profile's own.
        if store.trakt.isConnected,
           !store.activeProfile.isKidsProfile {
            let fetched = await store.trakt
                .fetchCalendarResult(days: days)
            for entry in fetched.entries.prefix(500) {
                guard entry.airDate >= now.addingTimeInterval(-24 * 3600),
                      entry.airDate <= horizon else { continue }
                entries.append(CalendarEntry(
                    metaID: entry.metaID, type: entry.type,
                    showName: entry.showName,
                    episodeLabel: entry.episodeLabel,
                    airDate: entry.airDate,
                    poster: posterByID[entry.metaID],
                    source: "Trakt"))
            }
            if entries.isEmpty {
                result.traktError = fetched.error
            }
        }

        // Local followed shows from add-on meta release dates:
        // library + watchlist + continue-watching series.
        var followed: [MediaCollection.Item] = []
        var seenShows = Set<String>()
        for item in store.activeProfile.library
            + store.activeProfile.watchlist
        where item.type == "series"
            && seenShows.insert(item.metaID).inserted {
            followed.append(item)
        }
        for item in store.activeProfile.continueItems
        where item.type == "series"
            && seenShows.insert(item.metaID).inserted {
            followed.append(MediaCollection.Item(
                metaID: item.metaID, type: item.type,
                name: item.name, poster: item.poster))
        }
        let checked = Array(followed.prefix(30))
        result.localShowsChecked = checked.count

        // Bounded-concurrency meta fetch (6 at a time) instead of
        // 30 sequential round-trips freezing the screen.
        let addons = store.enabledAddons
        let client = store.addonClient
        let addonEntries = await withTaskGroup(
            of: [CalendarEntry].self) { group in
            var collected: [CalendarEntry] = []
            var nextIndex = 0
            while nextIndex < min(6, checked.count) {
                let item = checked[nextIndex]
                nextIndex += 1
                group.addTask {
                    await localEntries(for: item, addons: addons,
                                       client: client,
                                       now: now, horizon: horizon)
                }
            }
            for await batch in group {
                collected.append(contentsOf: batch)
                if nextIndex < checked.count {
                    let item = checked[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await localEntries(for: item, addons: addons,
                                       client: client,
                                           now: now, horizon: horizon)
                    }
                }
            }
            return collected
        }
        entries.append(contentsOf: addonEntries)

        // De-duplicate (same title + episode + day; Trakt and local
        // labels for the same episode share the "S<season> E<ep>"
        // prefix), soonest first. Prefer the entry with a poster.
        var byKey: [String: CalendarEntry] = [:]
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyy-MM-dd"
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        for var entry in entries.prefix(1_000) {
            entry.showName = String(entry.showName.prefix(200))
            entry.episodeLabel = String(
                entry.episodeLabel.prefix(200))
            if let poster = entry.poster,
               !SecretRedactor.isAcceptableWebURL(poster) {
                entry.poster = nil
            }
            let episodeKey = entry.episodeLabel
                .components(separatedBy: " — ").first ?? ""
            // Type is part of identity: tmdb:123 the movie and
            // tmdb:123 the series are different titles.
            let key = entry.type + "|" + entry.metaID + "|"
                + episodeKey + "|"
                + dayFormatter.string(from: entry.airDate)
            if let existing = byKey[key] {
                if existing.poster == nil, entry.poster != nil {
                    byKey[key] = entry
                }
            } else {
                byKey[key] = entry
            }
        }
        result.entries = Array(byKey.values.sorted {
            $0.airDate < $1.airDate
        }.prefix(300))
        return result
    }

    /// Back-compat wrapper (entries only).
    @MainActor
    static func upcoming(store: AppStore, days: Int = 14) async
        -> [CalendarEntry] {
        await load(store: store, days: days).entries
    }

    private static func localEntries(
        for item: MediaCollection.Item,
        addons: [InstalledAddon],
        client: AddonClient,
        now: Date, horizon: Date) async -> [CalendarEntry] {
        var detail: MetaDetail?
        // Cap candidate add-ons per show: trying every
        // installed add-on sequentially for 30 shows is a
        // request storm against add-on servers.
        for addon in addons.prefix(6) {
            guard let resource = addon.manifest.resource(named: "meta"),
                  resource.matches(type: item.type, id: item.metaID)
            else { continue }
            if let loaded = try? await client.meta(
                addon: addon, type: item.type, id: item.metaID) {
                detail = loaded
                break
            }
        }
        guard let detail else { return [] }
        var entries: [CalendarEntry] = []
        for video in (detail.videos ?? []).prefix(500) {
            guard let released = video.released,
                  released.count <= 64,
                  let date = parseDate(released),
                  date >= now.addingTimeInterval(-24 * 3600),
                  date <= horizon else { continue }
            var label = String(video.displayTitle.prefix(160))
            if let season = video.season,
               let episode = video.episodeNumber,
               (0...100).contains(season),
               (1...10_000).contains(episode) {
                label = "S\(season) E\(episode) — \(label)"
            }
            entries.append(CalendarEntry(
                metaID: item.metaID, type: item.type,
                showName: String(detail.name.prefix(200)),
                episodeLabel: label,
                airDate: date,
                poster: [detail.poster, item.poster]
                    .compactMap { $0 }
                    .first {
                        SecretRedactor.isAcceptableWebURL($0)
                    },
                source: "إضافاتك"))
        }
        return entries
    }

    static func parseDate(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard trimmed.count <= 64 else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmed) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) { return date }
        // Common add-on variants: no colon in offset, date only,
        // or a plain timestamp without timezone.
        for format in ["yyyy-MM-dd'T'HH:mm:ss.SSSZ",
                       "yyyy-MM-dd'T'HH:mm:ssZ",
                       "yyyy-MM-dd'T'HH:mm:ss",
                       "yyyy-MM-dd HH:mm:ss",
                       "yyyy-MM-dd"] {
            let formatter = DateFormatter()
            formatter.dateFormat = format
            formatter.locale = Locale(identifier: "en_US_POSIX")
            // Date-only values are calendar days in the
            // user's timezone; parsing them as UTC midnight
            // showed episodes on the previous local evening.
            formatter.timeZone = format == "yyyy-MM-dd"
                ? TimeZone.current
                : TimeZone(secondsFromGMT: 0)
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }
        return nil
    }

    // MARK: Notifications (opt-in)

    /// Request permission — call ONLY when the user enables the toggle.
    /// tvOS cannot present user notifications, so this honestly
    /// reports not-granted there (the in-app calendar still works);
    /// it also keeps tvOS-unavailable UserNotifications members
    /// (authorization options / provisional status) out of the build.
    static func requestPermission() async -> Bool {
        #if os(tvOS)
        return false
        #else
        let center = UNUserNotificationCenter.current()
        return (try? await center.requestAuthorization(
            options: [.alert, .sound])) ?? false
        #endif
    }

    static func authorizationGranted() async -> Bool {
        #if os(tvOS)
        return false
        #else
        let settings = await UNUserNotificationCenter.current()
            .notificationSettings()
        return settings.authorizationStatus == .authorized
            || settings.authorizationStatus == .provisional
        #endif
    }

    /// (Re)schedule local notifications for upcoming episodes.
    /// No-op unless enabled in settings AND already authorized —
    /// never prompts from here.
    static func scheduleNotifications(entries: [CalendarEntry],
                                      enabled: Bool) async {
        #if os(tvOS)
        // tvOS has no user-notification presentation (title/body/sound
        // are unavailable); upcoming episodes stay in-app only.
        _ = entries
        _ = enabled
        return
        #else
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let ours = pending
            .filter { $0.identifier.hasPrefix("wamda.episode.") }
            .map { $0.identifier }
        center.removePendingNotificationRequests(withIdentifiers: ours)
        guard enabled, await authorizationGranted() else { return }

        var seenIdentifiers = Set<String>()
        for entry in entries.prefix(40)
        where entry.airDate > Date().addingTimeInterval(60)
            && seenIdentifiers.insert(entry.id).inserted {
            let content = UNMutableNotificationContent()
            content.title = String(entry.showName.prefix(120))
            content.body = entry.episodeLabel.isEmpty
                ? "حلقة جديدة متاحة الآن في Wamda"
                : "حلقة جديدة: \(String(entry.episodeLabel.prefix(160)))"
            content.sound = .default
            let components = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute],
                from: entry.airDate)
            let trigger = UNCalendarNotificationTrigger(
                dateMatching: components, repeats: false)
            let request = UNNotificationRequest(
                identifier: "wamda.episode.\(entry.id)",
                content: content, trigger: trigger)
            try? await center.add(request)
        }
        #endif
    }
}
