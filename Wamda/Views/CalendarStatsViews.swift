import SwiftUI

// MARK: - Upcoming episodes calendar (تقويم)

struct CalendarView: View {
    @EnvironmentObject private var store: AppStore
    @State private var result = CalendarLoadResult()
    @State private var isLoading = false
    @State private var loadedOnce = false
    /// Day groups computed once per load, not on every body pass.
    @State private var groupedDays: [DayGroup] = []
    /// إحصائيات has no top-bar item (exact 7-item bar), so
    /// it lives behind this toggle in the Calendar section
    /// instead of being unreachable.
    @State private var showStats = false

    private struct DayGroup: Identifiable {
        var day: String
        var title: String
        var entries: [CalendarEntry]
        var id: String { day }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                modeChip(store.tr("تقويم", "Calendar"),
                         selected: !showStats) {
                    showStats = false
                }
                modeChip(store.tr("إحصائيات", "Statistics"),
                         selected: showStats) {
                    showStats = true
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 90)
            .padding(.top, 36)
            if showStats {
                StatsView()
            } else {
                calendarScroll
            }
        }
        .task(id: "\(store.activeProfileID)|"
              + "\(store.settings.language.rawValue)") {
            await load()
        }
    }

    @MainActor
    private func modeChip(_ title: String, selected: Bool,
                          action: @escaping () -> Void)
        -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 28,
                              weight: selected
                                  ? .bold : .semibold))
                .foregroundColor(selected
                                 ? Color.black : Color.white)
                .padding(.horizontal, 34)
                .padding(.vertical, 14)
                .background(
                    Capsule(style: .continuous)
                        .fill(selected
                              ? Color.white
                              : Color.white.opacity(0.12)))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(
                                    selected ? 0.9 : 0.3),
                                lineWidth: 1.5))
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1.05, cornerRadius: 999,
            glassBorder: false))
    }

    private var calendarScroll: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 32) {
                Text(store.tr("تقويم الحلقات القادمة",
                              "Upcoming Episodes"))
                    .font(.system(size: 52, weight: .bold,
                                  design: store.settings.fontChoice.design))
                    .foregroundColor(store.palette.primaryText)
                    .lineLimit(2)
                Text(store.tr(
                    "حلقات أعمالك اللي تتابعها خلال ٣٠ يومًا، من تقويم Trakt وتواريخ إصدار الحلقات في إضافاتك.",
                    "Episodes of shows you follow in the next 30 days, from your Trakt calendar and episode release dates in your add-ons."))
                    .font(.system(size: 27))
                    .foregroundColor(store.palette.secondaryText)

                if loadedOnce && !result.traktConnected {
                    infoCard(
                        symbol: "link.badge.plus",
                        text: store.tr(
                            "Trakt غير مربوط — التقويم يعرض حاليًا حلقات مسلسلات قائمتك من إضافاتك فقط. اربط Trakt من قسم المزامنة عشان تظهر حلقات كل أعمالك اللي تتابعها هناك بعد.",
                            "Trakt isn't linked — showing episodes from your list via your add-ons only. Link Trakt in Sync to also see everything you follow there."))
                }
                if let traktError = result.traktError {
                    infoCard(
                        symbol: "exclamationmark.triangle",
                        text: store.tr(
                            "ما قدرنا نجيب تقويم Trakt هالمرة (\(traktError)). المعروض تحت من إضافاتك؛ جرّب ترجع للتقويم بعد شوي.",
                            "Couldn't load your Trakt calendar this time (\(traktError)). What's below is from your add-ons; try again shortly."))
                }

                if isLoading && result.entries.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 60)
                } else if loadedOnce && result.entries.isEmpty {
                    EmptyStateView(
                        symbol: "calendar",
                        title: store.tr("ما في حلقات قادمة",
                                        "No upcoming episodes"),
                        message: emptyMessage)
                        .frame(minHeight: 520)
                } else {
                    ForEach(groupedDays) { group in
                        VStack(alignment: .leading, spacing: 16) {
                            Text(group.title)
                                .font(.system(size: 36, weight: .bold))
                                .foregroundColor(Color.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            ForEach(group.entries) { entry in
                                entryRow(entry)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 90)
            .padding(.vertical, 60)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .focusSection()
    }

    @MainActor
    private var emptyMessage: String {
        if !result.traktConnected {
            return store.tr(
                "أضف مسلسلات لقائمتك وبتظهر مواعيد حلقاتها هنا من إضافاتك، أو اربط Trakt من قسم المزامنة لعرض تقويمك الكامل.",
                "Add shows to My List and their episode dates will appear here from your add-ons, or link Trakt in Sync for your full calendar.")
        }
        return store.tr(
            "Trakt مربوط، بس ما في حلقات أو أفلام مجدولة لأعمالك خلال ٣٠ يومًا. تابع مسلسلات أكثر في Trakt أو أضفها لقائمتك وبتظهر هنا.",
            "Trakt is linked, but nothing you follow is scheduled in the next 30 days. Follow more shows on Trakt or add them to My List.")
    }

    @MainActor
    private func infoCard(symbol: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 20) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .semibold))
                .foregroundColor(Color.white)
            Text(text)
                .font(.system(size: 27))
                .foregroundColor(store.palette.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(28)
        .frostedGlass(cornerRadius: 24)
    }

    @MainActor
    private func entryRow(_ entry: CalendarEntry) -> some View {
        NavigationLink(value: MetaPreview(
            id: entry.metaID, type: entry.type,
            name: entry.showName, poster: entry.poster)) {
            HStack(spacing: 24) {
                PosterImage(urlString: entry.poster,
                            title: entry.showName)
                    .frame(width: 110, height: 165)
                    .cornerRadius(12)
                VStack(alignment: .leading, spacing: 8) {
                    Text(entry.showName)
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundColor(store.palette.primaryText)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !entry.episodeLabel.isEmpty {
                        Text(entry.episodeLabel)
                            .font(.system(size: 27))
                            .foregroundColor(
                                store.palette.secondaryText)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Text(timeText(entry.airDate) + " • " + entry.source)
                        .font(.system(size: 24))
                        .foregroundColor(store.palette.secondaryText)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(28)
            .frostedGlass(cornerRadius: 24)
        }
        .buttonStyle(WamdaFocusButtonStyle(cornerRadius: 24,
                                           scale: 1.03))
    }

    @MainActor
    private func group(_ entries: [CalendarEntry]) -> [DayGroup] {
        let titleFormatter = DateFormatter()
        titleFormatter.locale = Locale(
            identifier: store.settings.language == .arabic
                ? "ar" : "en")
        titleFormatter.dateStyle = .full
        let dayKeyFormatter = DateFormatter()
        dayKeyFormatter.dateFormat = "yyyy-MM-dd"
        dayKeyFormatter.locale = Locale(identifier: "en_US_POSIX")
        var groups: [DayGroup] = []
        for entry in entries {
            let day = dayKeyFormatter.string(from: entry.airDate)
            if let index = groups.firstIndex(where: { $0.day == day }) {
                groups[index].entries.append(entry)
            } else {
                groups.append(DayGroup(
                    day: day,
                    title: titleFormatter.string(from: entry.airDate),
                    entries: [entry]))
            }
        }
        return groups
    }

    private func timeText(_ date: Date) -> String {
        DateFormatter.localizedString(
            from: date, dateStyle: .none, timeStyle: .short)
    }

    /// Kids profile: Trakt's calendar is account-wide, so
    /// only shows in THIS profile's list/continue may show
    /// (adult followed shows were a kids bypass). Season 0
    /// entries are specials — label them as such instead of
    /// a bare "S0 E1".
    @MainActor
    private func visibleEntries(
        _ entries: [CalendarEntry]) -> [CalendarEntry] {
        var visible = entries
        if store.activeProfile.isKidsProfile {
            let followed = Set(
                store.activeProfile.library.map(\.metaID)
                + store.activeProfile.watchlist.map(\.metaID)
                + store.activeProfile.continueItems
                    .map(\.metaID))
            visible = visible.filter {
                followed.contains($0.metaID)
            }
        }
        return visible.map { entry in
            var entry = entry
            if entry.episodeLabel.hasPrefix("S0 ") {
                let rest = entry.episodeLabel
                    .components(separatedBy: " — ")
                    .dropFirst().joined(separator: " — ")
                let special = store.tr("حلقة خاصة", "Special")
                entry.episodeLabel = rest.isEmpty
                    ? special : "\(special) — \(rest)"
            }
            return entry
        }
    }

    @MainActor
    private func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        // 30-day window (was 14).
        result = await CalendarService.load(
            store: store, days: 30)
        result.entries = visibleEntries(result.entries)
        groupedDays = group(result.entries)
        loadedOnce = true
        await CalendarService.scheduleNotifications(
            entries: result.entries,
            enabled: store.settings.episodeNotificationsEnabled)
    }
}

// MARK: - Viewing statistics (إحصائيات)
//
// Full-screen tvOS scale (item 21): flexible grid that fills the
// content width, large type, no fixed narrow frames. Cards are
// focusable so the remote can scroll the page.

struct StatsView: View {
    @EnvironmentObject private var store: AppStore
    @State private var traktStats: TraktStatsSummary?
    @State private var traktStatsLoaded = false

    @MainActor
    private var history: [WatchEvent] {
        store.activeProfile.watchHistory
    }

    @MainActor
    private var localHours: Double {
        history.reduce(0) { $0 + $1.seconds } / 3600
    }

    @MainActor
    private var completedMovies: Int {
        Set(history.filter { $0.completed && $0.type == "movie" }
            .map { $0.metaID }).count
    }

    @MainActor
    private var completedEpisodes: Int {
        Set(history.filter { $0.completed && $0.type != "movie" }
            .map { $0.videoID }).count
    }

    @MainActor
    private var topGenres: [(name: String, hours: Double)] {
        var totals: [String: Double] = [:]
        for event in history {
            for genre in event.genres {
                totals[genre, default: 0] += event.seconds
            }
        }
        return totals.sorted { $0.value > $1.value }
            .prefix(6).map { (name: $0.key, hours: $0.value / 3600) }
    }

    private let cardColumns = [
        GridItem(.flexible(), spacing: 28),
        GridItem(.flexible(), spacing: 28),
        GridItem(.flexible(), spacing: 28),
        GridItem(.flexible(), spacing: 28)
    ]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 40) {
                Text(store.tr("إحصائيات المشاهدة", "Viewing Statistics"))
                    .font(.system(size: 52, weight: .bold,
                                  design: store.settings.fontChoice.design))
                    .foregroundColor(store.palette.primaryText)
                    .lineLimit(2)

                sectionTitle(store.tr("في Wamda (هذا الملف)",
                                      "In Wamda (this profile)"))
                LazyVGrid(columns: cardColumns, spacing: 28) {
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
                    sectionTitle(store.tr("أكثر الأنواع مشاهدة",
                                          "Top Genres"))
                    ForEach(topGenres.indices, id: \.self) { genreIndex in
                        let genre = topGenres[genreIndex]
                        HStack(spacing: 24) {
                            Text(genre.name)
                                .font(.system(size: 30,
                                              weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .frame(width: 380, alignment: .leading)
                            ProgressView(
                                value: topGenres.first.map {
                                    genre.hours / max($0.hours, 0.01)
                                } ?? 0)
                                .tint(Color.white)
                                .frame(maxWidth: .infinity)
                            Text(String(format: "%.1f h", genre.hours))
                                .font(.system(size: 28))
                                .foregroundColor(
                                    store.palette.secondaryText)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .foregroundColor(store.palette.primaryText)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 20)
                        .frostedGlass(cornerRadius: 24)
                        .cardFocusScale(
                            cornerRadius: 24,
                            ringColor: Color.white)
                    }
                }

                if store.trakt.isConnected {
                    sectionTitle("Trakt")
                    if let traktStats {
                        LazyVGrid(columns: cardColumns, spacing: 28) {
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
                            .font(.system(size: 27))
                            .foregroundColor(store.palette.secondaryText)
                    } else if traktStatsLoaded {
                        Text(store.tr(
                            "ما قدرنا نجيب إحصائيات Trakt هالمرة — تأكد من الربط في قسم المزامنة وارجع هنا.",
                            "Couldn't load Trakt stats this time — check the link in Sync and come back."))
                            .font(.system(size: 27))
                            .foregroundColor(store.palette.secondaryText)
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 30)
                    }
                } else {
                    sectionTitle("Trakt")
                    Text(store.tr(
                        "اربط Trakt من قسم المزامنة عشان تشوف إحصائياتك الكاملة بما فيها مشاهدات Infuse.",
                        "Connect Trakt in the Sync section for full stats including Infuse viewing."))
                        .font(.system(size: 28))
                        .foregroundColor(store.palette.secondaryText)
                }

                if history.isEmpty {
                    Text(store.tr(
                        "لسا ما في جلسات مشاهدة مسجلة في Wamda — شغّل شيئًا وبتظهر إحصائياتك هنا.",
                        "No viewing sessions recorded in Wamda yet — play something and your stats will appear here."))
                        .font(.system(size: 28))
                        .foregroundColor(store.palette.secondaryText)
                }
            }
            .padding(.horizontal, 90)
            .padding(.vertical, 60)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .focusSection()
        .task(id: store.activeProfileID) { @MainActor in
            traktStats = nil
            traktStatsLoaded = false
            traktStats = await store.trakt.fetchStats()
            traktStatsLoaded = true
        }
    }

    @MainActor
    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 38, weight: .bold))
            .foregroundColor(Color.white)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
    }

    @MainActor
    private func statCard(title: String, value: String) -> some View {
        VStack(spacing: 12) {
            Text(value)
                .font(.system(size: 68, weight: .bold,
                              design: .rounded))
                .foregroundColor(Color.white)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(title)
                .font(.system(size: 27, weight: .medium))
                .foregroundColor(store.palette.secondaryText)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, minHeight: 220)
        .padding(28)
        .frostedGlass(cornerRadius: 24)
        .cardFocusScale(cornerRadius: 24,
                        ringColor: Color.white)
    }
}

// MARK: - Card focus (scale + ring, never an invisible focus stop)

/// Non-button cards (stats / genre rows) stay focusable so the
/// remote can scroll the page, with the same scale-and-ring
/// language as WamdaFocusButtonStyle instead of a bare
/// `.focusable()` that shows nothing when focused.
private struct CardFocusScaleModifier: ViewModifier {
    let cornerRadius: CGFloat
    let ringColor: Color
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .scaleEffect(isFocused ? 1.03 : 1)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius,
                                 style: .continuous)
                    .stroke(ringColor,
                            lineWidth: isFocused ? 4 : 0))
            .focused($isFocused)
            .animation(.easeOut(duration: 0.18), value: isFocused)
    }
}

private extension View {
    func cardFocusScale(cornerRadius: CGFloat,
                        ringColor: Color) -> some View {
        modifier(CardFocusScaleModifier(
            cornerRadius: cornerRadius, ringColor: ringColor))
    }
}
