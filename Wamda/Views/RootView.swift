import SwiftUI
import UIKit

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
    /// Explicit navigation path: pushed detail/person pages live
    /// here so the tvOS Menu button pops exactly one level instead
    /// of exiting the app.
    @State private var navPath = NavigationPath()
    // Screensaver idle tracking + auto-theme minute tick
    @State private var lastInteraction = Date()
    @State private var screensaverActive = false
    @State private var minuteTick = 0
    /// قائمتي nav highlight pulse, fired when a flown poster
    /// lands (store.myListPulseCount). The flight overlay draws
    /// its own arrival ring too, for when this chrome is covered
    /// by a pushed detail page.
    @State private var myListNavPulsing = false

    var body: some View {
        NavigationStack(path: $navPath) {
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
                            .lineLimit(3)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: 1200, alignment: .leading)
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
            .onChange(of: store.requestedAppSection) { _, requested in
                if let requested,
                   let target = AppSection(rawValue: requested) {
                    section = target
                    store.requestedAppSection = nil
                }
            }
            .onChange(of: store.pendingDetail) { _, pending in
                if let pending {
                    navPath.append(pending)
                    store.pendingDetail = nil
                }
            }
            // Menu/back at section level (settings/search/etc. are
            // sections, not pushed pages): return Home instead of
            // exiting. At Home root there is no handler, so Menu
            // keeps its system behaviour (exit). Pushed pages are
            // popped by the navigation stack / their own handler,
            // since this root content is not on screen then.
            .onExitCommand(perform: section == .home
                           ? nil : { handleSectionExit() })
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
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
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
        // قائمتي fly animation: above the NavigationStack so it
        // plays over pushed detail pages too; non-blocking.
        .overlay {
            MyListFlightOverlay()
        }
        .onChange(of: store.myListPulseCount) { _, _ in
            withAnimation(.easeOut(duration: 0.18)) {
                myListNavPulsing = true
            }
            withAnimation(.easeInOut(duration: 0.4).delay(0.18)) {
                myListNavPulsing = false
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
            // Idle tick: auto-theme boundary + screensaver. Any
            // focus movement counts as activity — poll the focus
            // system's focused item; if it changed, the user is
            // navigating, so reset the idle timer. (Previously
            // only section/playback changes reset it, so the
            // screensaver fired during active browsing.)
            var lastFocusedID: ObjectIdentifier?
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                ticks += 1
                if ticks % 5 == 0 { minuteTick += 1 }
                if let focused = Self.currentFocusedItem() {
                    let id = ObjectIdentifier(focused)
                    if id != lastFocusedID {
                        lastFocusedID = id
                        lastInteraction = Date()
                    }
                }
                let minutes = store.settings.screensaverMinutes
                if minutes > 0, !screensaverActive,
                   !store.isPlaybackActive,
                   navPath.isEmpty,
                   Date().timeIntervalSince(lastInteraction)
                       >= Double(minutes) * 60 {
                    screensaverActive = true
                }
            }
        }
        .onChange(of: section) { _, _ in lastInteraction = Date() }
        .onChange(of: navPath.count) { _, _ in
            lastInteraction = Date()
        }
        .onChange(of: store.isPlaybackActive) { _, active in
            if active {
                screensaverActive = false
            }
            lastInteraction = Date()
        }
        .environment(\.layoutDirection, store.settings.language.layoutDirection)
        .preferredColorScheme(.dark)
    }

    private func handleSectionExit() {
        section = .home
    }

    /// The view currently holding tvOS focus, if any. Used only
    /// to detect remote navigation activity for the screensaver
    /// idle timer; identity comparison, never retained strongly
    /// beyond the poll.
    @MainActor
    private static func currentFocusedItem() -> UIView? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        guard let window else { return nil }
        return UIFocusSystem.focusSystem(for: window)?
            .focusedItem as? UIView
    }

    /// Physical corner for the clock: يمين/يسار are explicit sides,
    /// so flip leading/trailing when the UI is RTL (Arabic).
    private var clockAlignment: Alignment {
        let wantsRight = store.settings.clockPosition == .right
        let isRTL = store.settings.language.layoutDirection
            == .rightToLeft
        return wantsRight != isRTL ? .topTrailing : .topLeading
    }

    /// Glassy capsule clock (Components.swift). It floats over
    /// hero/banner artwork on Home/Discover and never intercepts
    /// focus or presses (allowsHitTesting off in the capsule);
    /// Discover no longer has a filter row for it to overlap.
    private var clockView: some View {
        ClockCapsuleView()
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
            // Profile at the top, app logo at the bottom.
            profileChip
                .padding(.bottom, 28)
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
                    palette: store.palette,
                    fontSize: 28 * store.settings.textSize.scale,
                    design: store.settings.fontChoice.design)
            }
            .buttonStyle(.plain)
            brand
                .padding(.top, 28)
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
        HStack(spacing: 14) {
            profileChip
            Spacer(minLength: 12)
            ForEach(AppSection.allCases) { item in
                navButton(item, showTitle: true, compact: true)
            }
            Spacer(minLength: 12)
            brand
        }
        .padding(.horizontal, 48)
        .padding(.vertical, 20)
        .focusSection()
    }

    private var minimalBar: some View {
        HStack(spacing: 20) {
            ForEach(AppSection.allCases) { item in
                navButton(item, showTitle: false)
            }
            Spacer()
            profileChip
            brand
        }
        .padding(.horizontal, 60)
        .padding(.vertical, 16)
    }

    /// App logo: English wordmark only, no sparkle icon.
    private var brand: some View {
        Text("Wamda")
            .font(.system(size: 38, weight: .bold,
                          design: store.settings.fontChoice.design))
            .tracking(1)
            .foregroundColor(store.palette.primaryText)
            .lineLimit(1)
            .fixedSize()
            .accessibilityLabel("Wamda")
    }

    private var profileChip: some View {
        Button {
            showProfileSwitcher = true
        } label: {
            ProfileChipLabel(
                avatar: store.activeProfile.avatar,
                name: store.isGuestMode
                    ? store.tr("ضيف", "Guest")
                    : store.activeProfile.name,
                palette: store.palette)
        }
        .buttonStyle(.plain)
    }

    private func navButton(_ item: AppSection, showTitle: Bool,
                           compact: Bool = false) -> some View {
        Button {
            section = item
        } label: {
            NavButtonLabel(
                symbol: item.symbol,
                title: showTitle ? item.title(store) : nil,
                isSelected: section == item,
                palette: store.palette,
                fontSize: (compact ? 23 : 28)
                    * store.settings.textSize.scale,
                design: store.settings.fontChoice.design,
                compact: compact)
        }
        .buttonStyle(.plain)
        // قائمتي only: report its frame as the fly-animation
        // target, and pulse (accent ring + slight scale) when a
        // flown poster lands on it.
        .background {
            if item == .myList {
                MyListNavFrameReporter()
            }
        }
        .overlay {
            if item == .myList {
                RoundedRectangle(cornerRadius: 16,
                                 style: .continuous)
                    .stroke(store.palette.accent, lineWidth: 3)
                    .opacity(myListNavPulsing ? 0.95 : 0)
                    .allowsHitTesting(false)
            }
        }
        .scaleEffect(item == .myList && myListNavPulsing
                     ? 1.07 : 1.0)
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
                Text("Wamda")
                    .font(.system(size: 64, weight: .bold))
                    .tracking(1)
                    .foregroundColor(.white)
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
                                .lineLimit(2)
                                .minimumScaleFactor(0.7)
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


/// Sidebar/top-bar item. One focus treatment everywhere: the
/// palette's single focus ring colour over its focus fill, subtle
/// scale (capped at 1.05), no glow or second ring, so focus never
/// looks like two cursors and text never flips colour.
struct NavButtonLabel: View {
    @Environment(\.isFocused) private var isFocused
    let symbol: String
    let title: String?
    let isSelected: Bool
    let palette: ThemePalette
    let fontSize: CGFloat
    let design: Font.Design
    var compact: Bool = false

    var body: some View {
        HStack(spacing: compact ? 8 : 14) {
            Image(systemName: symbol)
                .frame(width: compact ? 30 : 40)
            if let title {
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if !compact {
                    Spacer(minLength: 0)
                }
            }
        }
        .font(.system(size: fontSize,
                      weight: isSelected || isFocused ? .bold : .regular,
                      design: design))
        .foregroundColor(isFocused ? palette.focusTextColor
                         : (isSelected ? palette.accent
                            : palette.primaryText))
        .padding(.horizontal, compact ? 16 : 22)
        .padding(.vertical, compact ? 10 : 14)
        .frame(maxWidth: title == nil || compact ? nil : .infinity,
               alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isFocused ? palette.focusFillColor
                      : (isSelected ? palette.accent.opacity(0.16)
                         : Color.clear)))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(isFocused ? palette.focusRingColor
                        : Color.clear,
                        lineWidth: palette.focusBorderWidth))
        .scaleEffect(isFocused
                     ? min(palette.focusScale, 1.05) : 1.0)
        .animation(.easeOut(
            duration: palette.focusAnimationDuration),
            value: isFocused)
    }
}

/// Profile chip label with the same single accent focus ring.
struct ProfileChipLabel: View {
    @Environment(\.isFocused) private var isFocused
    let avatar: ProfileAvatar
    let name: String
    let palette: ThemePalette

    var body: some View {
        HStack(spacing: 12) {
            ProfileAvatarView(avatar: avatar, size: 44)
            Text(name)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 18))
        }
        .foregroundColor(isFocused ? palette.focusTextColor
                         : palette.secondaryText)
        .font(.system(size: 24, weight: isFocused ? .bold : .regular))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isFocused ? palette.focusFillColor
                      : Color.clear))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(isFocused ? palette.focusRingColor
                        : Color.clear,
                        lineWidth: palette.focusBorderWidth))
        .scaleEffect(isFocused
                     ? min(palette.focusScale, 1.05) : 1.0)
        .animation(.easeOut(
            duration: palette.focusAnimationDuration),
            value: isFocused)
    }
}

/// Shared focus treatment for plain-style buttons/cards in Detail
/// and Browse: one accent ring + subtle scale (<=1.05), nothing
/// else, so focus never looks like two cursors.
struct AccentFocusRing<Content: View>: View {
    @Environment(\.isFocused) private var isFocused
    let palette: ThemePalette
    var cornerRadius: CGFloat = 18
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius,
                                 style: .continuous)
                    .stroke(isFocused ? palette.focusRingColor
                            : Color.clear,
                            lineWidth: palette.focusBorderWidth))
            .scaleEffect(isFocused
                         ? min(palette.focusScale, 1.05) : 1.0)
            .animation(.easeOut(
                duration: palette.focusAnimationDuration),
                value: isFocused)
    }
}
