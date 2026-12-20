import Foundation
import UserNotifications

// MARK: - Upcoming episodes calendar + local notifications
//
// Sources, merged and de-duplicated:
// 1. Trakt calendar (/calendars/my/shows + movies) when connected.
// 2. Local: episode release dates from add-on meta for series in the
//    user's library/watchlist (followed shows).
// Window: next 14 days. Notifications are local, opt-in only —
// permission is requested when the user enables the toggle, never
// on launch. tvOS shows local notification alerts while the app is
// installed; there is no notification centre history on tvOS.

struct CalendarEntry: Identifiable, Hashable {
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

enum CalendarService {
    @MainActor
    static func upcoming(store: AppStore, days: Int = 14) async
        -> [CalendarEntry] {
        let now = Date()
        let horizon = now.addingTimeInterval(
            Double(days) * 24 * 3600)
        var entries: [CalendarEntry] = []

        // Trakt calendar
        for entry in await store.trakt.fetchCalendar(days: days) {
            entries.append(CalendarEntry(
                metaID: entry.metaID, type: entry.type,
                showName: entry.showName,
                episodeLabel: entry.episodeLabel,
                airDate: entry.airDate, poster: nil, source: "Trakt"))
        }

        // Local followed shows from add-on meta release dates
        let followed = (store.activeProfile.library
            + store.activeProfile.watchlist)
            .filter { $0.type == "series" }
        var seenShows = Set<String>()
        let client = AddonClient()
        for item in followed.prefix(30)
        where seenShows.insert(item.metaID).inserted {
            var detail: MetaDetail?
            for addon in store.enabledAddons {
                guard let resource = addon.manifest.resource(named: "meta"),
                      resource.matches(type: item.type, id: item.metaID)
                else { continue }
                if let loaded = try? await client.meta(
                    addon: addon, type: item.type, id: item.metaID) {
                    detail = loaded
                    break
                }
            }
            guard let detail else { continue }
            for video in detail.videos ?? [] {
                guard let released = video.released,
                      let date = parseDate(released),
                      date >= now.addingTimeInterval(-24 * 3600),
                      date <= horizon else { continue }
                var label = video.displayTitle
                if let season = video.season,
                   let episode = video.episodeNumber {
                    label = "S\(season) E\(episode) — \(label)"
                }
                entries.append(CalendarEntry(
                    metaID: item.metaID, type: item.type,
                    showName: detail.name, episodeLabel: label,
                    airDate: date, poster: detail.poster ?? item.poster,
                    source: "إضافاتك"))
            }
        }

        // De-duplicate (same title + episode label + day), soonest first.
        var seen = Set<String>()
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyy-MM-dd"
        return entries
            .sorted { $0.airDate < $1.airDate }
            .filter { entry in
                let key = entry.metaID + "|"
                    + entry.episodeLabel.prefix(12) + "|"
                    + dayFormatter.string(from: entry.airDate)
                return seen.insert(String(key)).inserted
            }
    }

    static func parseDate(_ text: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: text) { return date }
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        day.locale = Locale(identifier: "en_US_POSIX")
        return day.date(from: text)
    }

    // MARK: Notifications (opt-in)

    /// Request permission — call ONLY when the user enables the toggle.
    static func requestPermission() async -> Bool {
        let center = UNUserNotificationCenter.current()
        return (try? await center.requestAuthorization(
            options: [.alert, .sound])) ?? false
    }

    static func authorizationGranted() async -> Bool {
        let settings = await UNUserNotificationCenter.current()
            .notificationSettings()
        return settings.authorizationStatus == .authorized
            || settings.authorizationStatus == .provisional
    }

    /// (Re)schedule local notifications for upcoming episodes.
    /// No-op unless enabled in settings AND already authorized —
    /// never prompts from here.
    static func scheduleNotifications(entries: [CalendarEntry],
                                      enabled: Bool) async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let ours = pending
            .filter { $0.identifier.hasPrefix("wamda.episode.") }
            .map { $0.identifier }
        center.removePendingNotificationRequests(withIdentifiers: ours)
        #if os(tvOS)
        // tvOS has no user-notification presentation (title/body/sound
        // are unavailable); upcoming episodes stay in-app only.
        _ = enabled
        return
        #else
        guard enabled, await authorizationGranted() else { return }

        for entry in entries.prefix(40) where entry.airDate > Date() {
            let content = UNMutableNotificationContent()
            content.title = entry.showName
            content.body = entry.episodeLabel.isEmpty
                ? "حلقة جديدة متاحة الآن في ومضة"
                : "حلقة جديدة: \(entry.episodeLabel)"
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
