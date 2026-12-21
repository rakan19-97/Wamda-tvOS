import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case home, discover, myList, library, search, calendar, stats, settings
    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .discover: return "safari.fill"
        case .myList: return "bookmark.fill"
        case .library: return "books.vertical.fill"
        case .calendar: return "calendar"
        case .stats: return "chart.bar.fill"
        case .search: return "magnifyingglass"
        case .settings: return "gearshape.fill"
        }
    }

    @MainActor
    func title(_ store: AppStore) -> String {
        switch self {
        case .home: return store.tr("الرئيسية", "Home")
        case .discover: return store.tr("اكتشف", "Discover")
        case .myList: return store.tr("قائمتي", "My List")
        case .library: return store.tr("مكتبتي", "My Library")
        case .calendar: return store.tr("تقويم", "Calendar")
        case .stats: return store.tr("إحصائيات", "Statistics")
        case .search: return store.tr("بحث", "Search")
        case .settings: return store.tr("الإعدادات", "Settings")
        }
    }
}

/// Root shell: navigation chrome follows the user's customization
/// (sidebar / top bar / none), language drives RTL, theme drives colors.
struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @State private var section: AppSection = .home
    @State private var showProfileSwitcher = false
    @State private var deepLinkDetail: MetaPreview?
    // Screensaver idle tracking + auto-theme minute tick
    @State private var lastInteraction = Date()
    @State private var screensaverActive = false
    @State private var minuteTick = 0

    var body: some View {
        NavigationStack {
            Group {
                switch store.settings.navigationStyle {
                case .sidebar:
                    HStack(spacing: 0) {
                        sidebar
                        content
                    }
                case .topBar:
                    VStack(spacing: 0) {
                        topBar
                        content
                    }
                case .none:
                    // No persistent chrome: sections switch from a minimal
                    // overlay bar that only carries icons + profile.
                    VStack(spacing: 0) {
                        minimalBar
                        content
                    }
                }
            }
            .background(
                ZStack {
                    store.palette.background
                    RadialGradient(
                        colors: [store.palette.accent.opacity(0.20),
                                 .clear],
                        center: .topTrailing,
                        startRadius: 60, endRadius: 1150)
                    LinearGradient(
                        colors: [.clear,
                                 Color.black.opacity(0.45)],
                        startPoint: .center,
                        endPoint: .bottom)
                }
                .ignoresSafeArea())
            .overlay(alignment: .top) {
                if let message = store.externalPlaybackMessage {
                    HStack(spacing: 20) {
                        Text(message)
                            .font(.system(size: 26))
                            .foregroundColor(.white)
                        Button(store.tr("حسنًا", "OK")) {
                            store.externalPlaybackMessage = nil
                        }
                    }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 18)
                    .background(Color.black.opacity(0.85))
                    .cornerRadius(16)
                    .padding(.top, 40)
                }
            }
            .navigationDestination(for: MetaPreview.self) { meta in
                DetailView(preview: meta)
            }
            .navigationDestination(for: PersonRef.self) { person in
                PersonWorksView(person: person)
            }
            .navigationDestination(item: $deepLinkDetail) { meta in
                DetailView(preview: meta)
            }
            .onChange(of: store.requestedAppSection) { _, requested in
                if let requested,
                   let target = AppSection(rawValue: requested) {
                    section = target
                    store.requestedAppSection = nil
                }
            }
            .onChange(of: store.pendingDetail) { _, pending in
                if let pending {
                    deepLinkDetail = pending
                    store.pendingDetail = nil
                }
            }
            .sheet(isPresented: $showProfileSwitcher) {
                ProfileSwitcherView()
                    .environmentObject(store)
            }
            .sheet(item: Binding(
                get: { store.pinChallenge },
                set: { store.pinChallenge = $0 })) { challenge in
                PINEntryView(challenge: challenge)
                    .environmentObject(store)
            }
        }
        .overlay(alignment: clockAlignment) {
            if store.settings.showClock,
               !(store.cinemaModeActive && store.isPlaybackActive) {
                // minuteTick read: recompute effective theme hourly
                let _ = minuteTick
                // Explicit side chosen by the user, independent of
                // RTL: force LTR inside the clock container so
                // يمين always means the physical right corner.
                clockView
                    .environment(\.layoutDirection, .leftToRight)
                    .padding(.horizontal, 48)
                    .padding(.top, 28)
            }
        }
        .overlay(alignment: .bottom) {
            if store.isGuestMode {
                HStack(spacing: 24) {
                    Label(store.tr(
                        "وضع الضيف — ما ينحفظ تاريخ ولا قائمة ولا تقييم",
                        "Guest mode — no history, list, or ratings saved"),
                        systemImage: "person.crop.circle.badge.questionmark")
                        .font(.system(size: 25, weight: .semibold))
                        .foregroundColor(.white)
                    Button(store.tr("إنهاء وضع الضيف", "Exit Guest Mode")) {
                        store.exitGuestMode()
                    }
                    .font(.system(size: 25, weight: .bold))
                    .foregroundColor(store.palette.accent)
                }
                .padding(.horizontal, 34)
                .padding(.vertical, 18)
                .background(Color.black.opacity(0.85))
                .cornerRadius(18)
                .padding(.bottom, 36)
            }
        }
        .fullScreenCover(isPresented: $screensaverActive) {
            ScreensaverView {
                screensaverActive = false
                lastInteraction = Date()
            }
            .environmentObject(store)
        }
        .task {
            // Minute tick: auto-theme boundary + screensaver idle.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                minuteTick += 1
                let minutes = store.settings.screensaverMinutes
                if minutes > 0, !screensaverActive,
                   !store.isPlaybackActive,
                   Date().timeIntervalSince(lastInteraction)
                       >= Double(minutes) * 60 {
                    screensaverActive = true
                }
            }
        }
        .onChange(of: section) { _, _ in lastInteraction = Date() }
        .onChange(of: store.isPlaybackActive) { _, active in
            if active {
                screensaverActive = false
            }
            lastInteraction = Date()
        }
        .environment(\.layoutDirection, store.settings.language.layoutDirection)
        .preferredColorScheme(.dark)
    }

    /// Physical corner for the clock: يمين/يسار are explicit sides,
    /// so flip leading/trailing when the UI is RTL (Arabic).
    private var clockAlignment: Alignment {
        let wantsRight = store.settings.clockPosition == .right
        let isRTL = store.settings.language.layoutDirection
            == .rightToLeft
        return wantsRight != isRTL ? .topTrailing : .topLeading
    }

    private var clockView: some View {
        TimelineView(.everyMinute) { context in
            Text(context.date, format: .dateTime
                .hour().minute())
                .font(.system(size: 30, weight: .semibold,
                              design: .rounded))
                .foregroundColor(.white)
                .padding(.horizontal, 22)
                .padding(.vertical, 10)
                .background(Color.black.opacity(0.45))
                .cornerRadius(14)
        }
        .environment(\.locale, Locale(
            identifier: store.settings.language == .arabic
                ? "ar" : "en"))
    }

    @ViewBuilder
    private var content: some View {
        switch section {
        case .home: HomeView()
        case .discover: DiscoverView()
        case .myList: MyListView()
        case .library: LibraryView()
        case .calendar: CalendarView()
        case .stats: StatsView()
        case .search: SearchView()
        case .settings: SettingsView()
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            brand
                .padding(.bottom, 32)
            ForEach(AppSection.allCases) { item in
                navButton(item, showTitle: true)
            }
            Spacer()
            // Origin-style quick route to add-on management.
            Button {
                store.requestedSettingsSection = "addons"
                section = .settings
            } label: {
                NavButtonLabel(
                    symbol: "puzzlepiece.extension.fill",
                    title: store.tr("الإضافات", "Add-ons"),
                    isSelected: false,
                    accent: store.palette.accent,
                    textColor: store.palette.primaryText,
                    fontSize: 28 * store.settings.textSize.scale,
                    design: store.settings.fontChoice.design)
            }
            .buttonStyle(.plain)
            profileChip
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 48)
        .frame(width: 330)
        .background(.ultraThinMaterial.opacity(0.55))
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(width: 1)
        }
        .focusSection()
    }

    private var topBar: some View {
        HStack(spacing: 24) {
            brand
            Spacer()
            ForEach(AppSection.allCases) { item in
                navButton(item, showTitle: true)
            }
            profileChip
        }
        .padding(.horizontal, 60)
        .padding(.vertical, 24)
    }

    private var minimalBar: some View {
        HStack(spacing: 20) {
            ForEach(AppSection.allCases) { item in
                navButton(item, showTitle: false)
            }
            Spacer()
            profileChip
        }
        .padding(.horizontal, 60)
        .padding(.vertical, 16)
    }

    private var brand: some View {
        HStack(spacing: 14) {
            Image(systemName: "sparkles")
                .foregroundColor(store.palette.accent)
            Text(store.tr("ومضة", "Wamda"))
                .font(.system(size: 40, weight: .bold,
                              design: store.settings.fontChoice.design))
                .foregroundColor(store.palette.primaryText)
        }
    }

    private var profileChip: some View {
        Button {
            showProfileSwitcher = true
        } label: {
            HStack(spacing: 12) {
                ProfileAvatarView(avatar: store.activeProfile.avatar,
                                  size: 44)
                Text(store.isGuestMode
                     ? store.tr("ضيف", "Guest")
                     : store.activeProfile.name)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 18))
            }
            .foregroundColor(store.palette.secondaryText)
            .font(.system(size: 24))
        }
        .buttonStyle(.plain)
    }

    private func navButton(_ item: AppSection, showTitle: Bool) -> some View {
        Button {
            section = item
        } label: {
            NavButtonLabel(
                symbol: item.symbol,
                title: showTitle ? item.title(store) : nil,
                isSelected: section == item,
                accent: store.palette.accent,
                textColor: store.palette.primaryText,
                fontSize: 28 * store.settings.textSize.scale,
                design: store.settings.fontChoice.design)
        }
        .buttonStyle(.plain)
    }
}


// MARK: - Screensaver (شاشة التوقف)

/// Slow crossfading posters/backdrops from the user's list with a
/// clock. Any remote press exits (Select/Menu/move). Never shown
/// during playback (RootView gates on isPlaybackActive).
struct ScreensaverView: View {
    @EnvironmentObject private var store: AppStore
    var onExit: () -> Void
    @State private var index = 0
    @FocusState private var focused: Bool

    private var items: [MediaCollection.Item] {
        store.myListItems.filter {
            $0.background != nil || $0.poster != nil
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if items.isEmpty {
                VStack(spacing: 24) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 90))
                        .foregroundColor(store.palette.accent)
                    Text(store.tr("ومضة", "Wamda"))
                        .font(.system(size: 64, weight: .bold))
                        .foregroundColor(.white)
                }
            } else {
                let item = items[index % items.count]
                PosterImage(
                    urlString: item.background ?? item.poster,
                    title: item.name, kind: .backdrop)
                    .ignoresSafeArea()
                    .id(item.metaID)
                    .transition(.opacity)
                LinearGradient(
                    colors: [.clear, .black.opacity(0.75)],
                    startPoint: .center, endPoint: .bottom)
                    .ignoresSafeArea()
                VStack {
                    Spacer()
                    HStack {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(item.name)
                                .font(.system(size: 48, weight: .bold))
                                .foregroundColor(.white)
                            if let year = item.year {
                                Text(String(year))
                                    .font(.system(size: 28))
                                    .foregroundColor(
                                        .white.opacity(0.8))
                            }
                        }
                        Spacer()
                        TimelineView(.everyMinute) { context in
                            Text(context.date, format: .dateTime
                                .hour().minute())
                                .font(.system(size: 56, weight: .bold,
                                              design: .rounded))
                                .foregroundColor(.white)
                        }
                    }
                    .padding(64)
                }
            }
            // Invisible full-screen focus target: any press exits.
            Button("") { onExit() }
                .opacity(0.01)
                .focused($focused)
        }
        .onAppear { focused = true }
        .onExitCommand { onExit() }
        .onMoveCommand { _ in onExit() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if !items.isEmpty {
                    withAnimation(.easeInOut(duration: 2)) {
                        index += 1
                    }
                }
            }
        }
    }
}


/// Sidebar/top-bar item with tvOS focus scale + accent glow.
struct NavButtonLabel: View {
    @Environment(\.isFocused) private var isFocused
    let symbol: String
    let title: String?
    let isSelected: Bool
    let accent: Color
    let textColor: Color
    let fontSize: CGFloat
    let design: Font.Design

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .frame(width: 40)
            if let title {
                Text(title)
                Spacer(minLength: 0)
            }
        }
        .font(.system(size: fontSize,
                      weight: isSelected || isFocused ? .bold : .regular,
                      design: design))
        .foregroundColor(isFocused ? .black
                         : (isSelected ? accent : textColor))
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .frame(maxWidth: title == nil ? nil : .infinity,
               alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isFocused ? accent
                      : (isSelected ? accent.opacity(0.16)
                         : Color.clear)))
        .shadow(color: isFocused ? accent.opacity(0.55) : .clear,
                radius: 18, y: 4)
        .scaleEffect(isFocused ? 1.04 : 1.0)
        .animation(.easeOut(duration: 0.18), value: isFocused)
    }
}
