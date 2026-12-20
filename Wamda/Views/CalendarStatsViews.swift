import SwiftUI

// MARK: - Upcoming episodes calendar (تقويم)

struct CalendarView: View {
    @EnvironmentObject private var store: AppStore
    @State private var entries: [CalendarEntry] = []
    @State private var isLoading = false
    @State private var loadedOnce = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                Text(store.tr("تقويم الحلقات القادمة",
                              "Upcoming Episodes"))
                    .font(.system(size: 48, weight: .bold,
                                  design: store.settings.fontChoice.design))
                    .foregroundColor(store.palette.primaryText)
                Text(store.tr(
                    "حلقات أعمالك اللي تتابعها خلال ١٤ يومًا، من تقويم Trakt وتواريخ إصدار الحلقات في إضافاتك.",
                    "Episodes of shows you follow in the next 14 days, from your Trakt calendar and episode release dates in your add-ons."))
                    .foregroundColor(store.palette.secondaryText)

                if isLoading && entries.isEmpty {
                    ProgressView()
                } else if loadedOnce && entries.isEmpty {
                    EmptyStateView(
                        symbol: "calendar",
                        title: store.tr("ما في حلقات قادمة",
                                        "No upcoming episodes"),
                        message: store.tr(
                            "أضف مسلسلات لقائمتك، أو اربط Trakt، وبتظهر مواعيد حلقاتها هنا.",
                            "Add shows to My List, or connect Trakt, and their episode dates will appear here."))
                } else {
                    ForEach(groupedDays, id: \.day) { group in
                        VStack(alignment: .leading, spacing: 16) {
                            Text(group.title)
                                .font(.system(size: 34, weight: .bold))
                                .foregroundColor(store.palette.accent)
                            ForEach(group.entries) { entry in
                                NavigationLink(value: MetaPreview(
                                    id: entry.metaID, type: entry.type,
                                    name: entry.showName,
                                    poster: entry.poster)) {
                                    HStack(spacing: 24) {
                                        PosterImage(
                                            urlString: entry.poster,
                                            title: entry.showName)
                                            .frame(width: 110, height: 165)
                                            .cornerRadius(12)
                                        VStack(alignment: .leading,
                                               spacing: 8) {
                                            Text(entry.showName)
                                                .font(.system(
                                                    size: 32,
                                                    weight: .semibold))
                                                .foregroundColor(
                                                    store.palette
                                                        .primaryText)
                                            if !entry.episodeLabel.isEmpty {
                                                Text(entry.episodeLabel)
                                                    .font(.system(size: 26))
                                                    .foregroundColor(
                                                        store.palette
                                                            .secondaryText)
                                            }
                                            Text(timeText(entry.airDate)
                                                 + " • " + entry.source)
                                                .font(.system(size: 23))
                                                .foregroundColor(
                                                    store.palette
                                                        .secondaryText)
                                        }
                                        Spacer()
                                    }
                                    .padding(20)
                                    .background(store.palette.surface)
                                    .cornerRadius(18)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 60)
            .padding(.vertical, 48)
        }
        .focusSection()
        .task { await load() }
    }

    private var groupedDays: [(day: String, title: String,
                                entries: [CalendarEntry])] {
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyy-MM-dd"
        let titleFormatter = DateFormatter()
        titleFormatter.locale = Locale(
            identifier: store.settings.language == .arabic
                ? "ar" : "en")
        titleFormatter.dateStyle = .full
        var groups: [(String, String, [CalendarEntry])] = []
        for entry in entries {
            let day = dayFormatter.string(from: entry.airDate)
            if let index = groups.firstIndex(where: { $0.0 == day }) {
                groups[index].2.append(entry)
            } else {
                groups.append((day,
                               titleFormatter.string(from: entry.airDate),
                               [entry]))
            }
        }
        return groups.map { (day: $0.0, title: $0.1, entries: $0.2) }
    }

    private func timeText(_ date: Date) -> String {
        DateFormatter.localizedString(
            from: date, dateStyle: .none, timeStyle: .short)
    }

    private func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        entries = await CalendarService.upcoming(store: store)
        loadedOnce = true
        await CalendarService.scheduleNotifications(
            entries: entries,
            enabled: store.settings.episodeNotificationsEnabled)
    }
}

// MARK: - Viewing statistics (إحصائيات)

struct StatsView: View {
    @EnvironmentObject private var store: AppStore
    @State private var traktStats: TraktStatsSummary?

    private var history: [WatchEvent] {
        store.activeProfile.watchHistory
    }

    private var localHours: Double {
        history.reduce(0) { $0 + $1.seconds } / 3600
    }

    private var completedMovies: Int {
        Set(history.filter { $0.completed && $0.type == "movie" }
            .map { $0.metaID }).count
    }

    private var completedEpisodes: Int {
        Set(history.filter { $0.completed && $0.type != "movie" }
            .map { $0.videoID }).count
    }

    private var topGenres: [(String, Double)] {
        var totals: [String: Double] = [:]
        for event in history {
            for genre in event.genres {
                totals[genre, default: 0] += event.seconds
            }
        }
        return totals.sorted { $0.value > $1.value }
            .prefix(6).map { ($0.key, $0.value / 3600) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                Text(store.tr("إحصائيات المشاهدة", "Viewing Statistics"))
                    .font(.system(size: 48, weight: .bold,
                                  design: store.settings.fontChoice.design))
                    .foregroundColor(store.palette.primaryText)
                    .focusable()

                Text(store.tr("في ومضة (هذا الملف)",
                              "In Wamda (this profile)"))
                    .font(.system(size: 34, weight: .bold))
                    .foregroundColor(store.palette.accent)
                HStack(spacing: 24) {
                    statCard(
                        title: store.tr("ساعات مشاهدة", "Hours Watched"),
                        value: String(format: "%.1f", localHours))
                    statCard(
                        title: store.tr("أفلام أكملتها",
                                        "Movies Completed"),
                        value: "\(completedMovies)")
                    statCard(
                        title: store.tr("حلقات أكملتها",
                                        "Episodes Completed"),
                        value: "\(completedEpisodes)")
                    statCard(
                        title: store.tr("عناوين في سجلك",
                                        "Titles in History"),
                        value: "\(Set(history.map { $0.metaID }).count)")
                }

                if !topGenres.isEmpty {
                    Text(store.tr("أكثر الأنواع مشاهدة",
                                  "Top Genres"))
                        .font(.system(size: 34, weight: .bold))
                        .foregroundColor(store.palette.accent)
                    ForEach(topGenres, id: \.0) { genre in
                        HStack(spacing: 20) {
                            Text(genre.0)
                                .frame(width: 420, alignment: .leading)
                            ProgressView(
                                value: topGenres.first.map {
                                    genre.1 / max($0.1, 0.01)
                                } ?? 0)
                                .tint(store.palette.accent)
                            Text(String(format: "%.1f h", genre.1))
                                .foregroundColor(
                                    store.palette.secondaryText)
                        }
                        .font(.system(size: 27))
                        .foregroundColor(store.palette.primaryText)
                    }
                }

                if store.trakt.isConnected {
                    Text("Trakt")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundColor(store.palette.accent)
                    if let traktStats {
                        HStack(spacing: 24) {
                            statCard(
                                title: store.tr("أفلام على Trakt",
                                                "Trakt Movies"),
                                value: "\(traktStats.moviesWatched)")
                            statCard(
                                title: store.tr("حلقات على Trakt",
                                                "Trakt Episodes"),
                                value: "\(traktStats.episodesWatched)")
                            statCard(
                                title: store.tr("مسلسلات على Trakt",
                                                "Trakt Shows"),
                                value: "\(traktStats.showsWatched)")
                            statCard(
                                title: store.tr("ساعات على Trakt",
                                                "Trakt Hours"),
                                value: String(
                                    format: "%.0f",
                                    Double(traktStats.movieMinutes
                                           + traktStats.episodeMinutes)
                                        / 60))
                        }
                        Text(store.tr(
                            "أرقام Trakt تشمل مشاهداتك في Infuse والتطبيقات المرتبطة بعد.",
                            "Trakt numbers include your Infuse and other connected-app viewing too."))
                            .foregroundColor(store.palette.secondaryText)
                    } else {
                        ProgressView()
                    }
                } else {
                    Text(store.tr(
                        "اربط Trakt من قسم المزامنة عشان تشوف إحصائياتك الكاملة بما فيها مشاهدات Infuse.",
                        "Connect Trakt in the Sync section for full stats including Infuse viewing."))
                        .foregroundColor(store.palette.secondaryText)
                }

                if history.isEmpty {
                    Text(store.tr(
                        "لسا ما في جلسات مشاهدة مسجلة في ومضة — شغّل شيئًا وبتظهر إحصائياتك هنا.",
                        "No viewing sessions recorded in Wamda yet — play something and your stats will appear here."))
                        .foregroundColor(store.palette.secondaryText)
                }
            }
            .padding(.horizontal, 60)
            .padding(.vertical, 48)
        }
        .focusSection()
        .task {
            traktStats = await store.trakt.fetchStats()
        }
    }

    private func statCard(title: String, value: String) -> some View {
        VStack(spacing: 10) {
            Text(value)
                .font(.system(size: 52, weight: .bold))
                .foregroundColor(store.palette.accent)
            Text(title)
                .font(.system(size: 24))
                .foregroundColor(store.palette.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(width: 300)
        .padding(.vertical, 28)
        .background(store.palette.surface)
        .cornerRadius(20)
    }
}
