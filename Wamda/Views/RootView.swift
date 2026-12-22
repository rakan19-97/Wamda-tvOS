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
/// (top bar / sidebar / none), language drives RTL, theme drives
/// colors. Chrome OVERLAYS the content instead of sitting beside
/// it, so the Home/Discover hero banner is truly full-screen
/// edge-to-edge under a translucent sidebar or the glass top-bar
/// pill (items 19/50). Non-banner sections are inset clear of
/// the chrome; banner sections inset only their rows/text via
/// `wamdaLeadingChromeInset`.
struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.scenePhase) private var scenePhase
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
    /// Chrome focus by item id (section raw value / "profile" /
    /// "addons"), so banner move-up and screensaver dismissal can
    /// restore focus to the CURRENT section's chrome item instead
    /// of the system default (which read as "focus jumps Home").
    @FocusState private var chromeFocus: String?
    @FocusState private var guestExitFocused: Bool
    /// Home claims initial focus (hero banner) exactly once per
    /// launch; returning to Home from another section keeps
    /// focus in the chrome the user is navigating.
    @State private var homeInitialFocusClaimed = false
    /// Launch splash, shown once per launch when enabled in
    /// Appearance settings; any remote press skips it.
    @State private var splashDone = false

    private var isBannerSection: Bool {
        section == .home || section == .discover
    }

    /// Sidebar width, shared by the overlay and content insets.
    /// 360 = 90 leading safe margin + nav column + 36 trailing.
    private var sidebarWidth: CGFloat { 360 }

    var body: some View {
        NavigationStack(path: $navPath) {
            ZStack {
                ThemedBackgroundView()
                content
                    .padding(.leading, contentLeadingInset)
                    .padding(.top, contentTopInset)
                    .environment(\.wamdaLeadingChromeInset,
                                 bannerLeadingInset)
                    .focusSection()
                chrome
            }
            .overlay(alignment: .top) {
                if let message = store.externalPlaybackMessage {
                    HStack(spacing: 20) {
                        Text(message)
                            .font(WamdaTypography.font(
                                store.settings, size: 27))
                            .foregroundColor(.white)
                            .lineLimit(3)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: 1200, alignment: .leading)
                        Button {
                            store.externalPlaybackMessage = nil
                            // The OK button is about to vanish;
                            // land focus on the current section's
                            // chrome item instead of dropping it.
                            chromeFocus = section.rawValue
                        } label: {
                            Text(store.tr("حسنًا", "OK"))
                                .font(WamdaTypography.font(
                                    store.settings, size: 27,
                                    weight: .bold))
                                .foregroundColor(
                                    store.palette.primaryText)
                                .padding(.horizontal, 30)
                                .padding(.vertical, 12)
                                .background(store.palette.surface)
                                .cornerRadius(14)
                        }
                        .buttonStyle(WamdaFocusButtonStyle(
                            cornerRadius: 14, scale: 1.05))
                    }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 18)
                    .background(Color.black.opacity(0.85))
                    .cornerRadius(16)
                    .padding(.horizontal, 90)
                    .padding(.top, 160)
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
                    // Programmatic jumps (onboarding -> add-ons,
                    // empty-state -> settings) remove the pressed
                    // button; move focus to the matching chrome
                    // item so it is never dropped. The minimal
                    // bar has no add-ons item, so it lands on
                    // Settings itself there.
                    if target == .settings,
                       store.requestedSettingsSection == "addons",
                       store.settings.navigationStyle != .none {
                        chromeFocus = "addons"
                    } else {
                        chromeFocus = target.rawValue
                    }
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
                // Padding keeps the capsule clear of the profile
                // picture / sidebar / top-bar pill (item 7).
                clockView
                    .environment(\.layoutDirection, .leftToRight)
                    .padding(.horizontal, clockHorizontalPadding)
                    .padding(.top, clockTopPadding)
            }
        }
        .overlay(alignment: .bottom) {
            if store.isGuestMode {
                guestBar
            }
        }
        // قائمتي fly animation: above the NavigationStack so it
        // plays over pushed detail pages too; non-blocking.
        .overlay {
            MyListFlightOverlay()
        }
        .overlay {
            if store.settings.splashEnabled, !splashDone {
                SplashView(
                    soundEnabled: store.settings.splashSoundEnabled
                ) {
                    splashDone = true
                    lastInteraction = Date()
                    chromeFocus = section.rawValue
                }
                .ignoresSafeArea()
            }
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
            // Add-on catalog posters, not the old black+name
            // screen (items 9/10).
            ScreensaverPostersView {
                screensaverActive = false
                lastInteraction = Date()
                // Restore focus to the current section's chrome
                // item, never the default first item (Home).
                chromeFocus = section.rawValue
            }
            .environmentObject(store)
        }
        .task {
            // Idle tick: auto-theme boundary + screensaver. Any
            // focus movement counts as activity — poll the focus
            // system's focused item; if it changed, the user is
            // navigating, so reset the idle timer.
            var lastFocusedID: ObjectIdentifier?
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                ticks += 1
                if ticks % 10 == 0 { minuteTick += 1 }
                if let focused = Self.currentFocusedItem() {
                    let id = ObjectIdentifier(focused)
                    if id != lastFocusedID {
                        lastFocusedID = id
                        lastInteraction = Date()
                    }
                }
                let minutes = store.settings.screensaverMinutes
                if minutes > 0, !screensaverActive,
                   screensaverAllowed,
                   Date().timeIntervalSince(lastInteraction)
                       >= Double(minutes) * 60 {
                    screensaverActive = true
                }
            }
        }
        // Every interaction surface resets the idle timer:
        // section switches, push/pop, playback start/stop,
        // sheets, guest mode, returning to the app.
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
        .onChange(of: showProfileSwitcher) { _, shown in
            lastInteraction = Date()
            if !shown {
                // Sheet dismissal returns focus to the profile
                // button that opened it (guest-mode exit focus,
                // set on its own delay, still wins after this).
                chromeFocus = "profile"
            }
        }
        .onChange(of: store.pinChallenge?.id) { _, _ in
            lastInteraction = Date()
        }
        .onChange(of: store.isGuestMode) { _, isGuest in
            lastInteraction = Date()
            if isGuest {
                // The exit button must be reachable the moment
                // guest mode starts (item 1): land focus on it
                // once the profile sheet has dismissed.
                Task { @MainActor in
                    try? await Task.sleep(
                        nanoseconds: 600_000_000)
                    if store.isGuestMode {
                        guestExitFocused = true
                    }
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                lastInteraction = Date()
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaFocusChrome)) { _ in
            lastInteraction = Date()
            chromeFocus = section == .home
                ? "home" : section.rawValue
        }
        .environment(\.layoutDirection, store.settings.language.layoutDirection)
        .preferredColorScheme(.dark)
    }

    /// Never mid-use: no screensaver during playback, over a
    /// sheet/PIN entry, or while the user is in Settings/Search
    /// (idle-on-a-setting must not yank them out — item 15).
    private var screensaverAllowed: Bool {
        !store.isPlaybackActive
            && !showProfileSwitcher
            && store.pinChallenge == nil
            && store.externalPlaybackMessage == nil
            && section != .settings
            && section != .search
    }

    private func handleSectionExit() {
        section = .home
        chromeFocus = "home"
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

    // MARK: Clock placement (clear of profile/sidebar, item 7)

    /// Physical corner for the clock. In the approved top-bar
    /// shape the capsule is always top-right, clear of the
    /// wordmark/profile cluster on the left; other chrome styles
    /// follow the user's clock-position setting (يمين/يسار are
    /// explicit physical sides, flipped under RTL).
    private var clockAlignment: Alignment {
        if store.settings.navigationStyle == .topBar {
            let isRTL = store.settings.language.layoutDirection
                == .rightToLeft
            return isRTL ? .topLeading : .topTrailing
        }
        let wantsRight = store.settings.clockPosition == .right
        let isRTL = store.settings.language.layoutDirection
            == .rightToLeft
        return wantsRight != isRTL ? .topTrailing : .topLeading
    }

    private var clockHorizontalPadding: CGFloat {
        // Sidebar on the same physical side as the clock: inset
        // past it so the capsule never sits on the profile chip.
        guard store.settings.navigationStyle == .sidebar else {
            return 90
        }
        let isRTL = store.settings.language.layoutDirection
            == .rightToLeft
        let sidebarOnRight = isRTL
        let clockOnRight = store.settings.clockPosition == .right
        return sidebarOnRight == clockOnRight
            ? sidebarWidth + 40 : 90
    }

    private var clockTopPadding: CGFloat {
        // Top bar: capsule (~60 tall) centres on the 76-tall bar
        // that starts at the 60 top margin. Sidebar: level with
        // its 60 top inset. Minimal bar carries profile/brand
        // across the top; the capsule drops below it (60 + 76 +
        // 20) instead of overlapping.
        switch store.settings.navigationStyle {
        case .topBar: return 68
        case .sidebar: return 60
        case .none: return 156
        }
    }

    /// Glassy capsule clock (Components.swift). It floats over
    /// hero/banner artwork and never intercepts focus or presses
    /// (allowsHitTesting off in the capsule).
    private var clockView: some View {
        ClockCapsuleView()
    }

    // MARK: Guest bar (item 1: exit reachable)

    private var guestBar: some View {
        HStack(spacing: 24) {
            Label(store.tr(
                "وضع الضيف — ما ينحفظ تاريخ ولا قائمة ولا تقييم",
                "Guest mode — no history, list, or ratings saved"),
                systemImage: "person.crop.circle.badge.questionmark")
                .font(WamdaTypography.font(
                    store.settings, size: 27, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            Button {
                store.exitGuestMode()
                // This bar disappears on exit; return focus to
                // the profile button instead of dropping it.
                chromeFocus = "profile"
            } label: {
                Text(store.tr("إنهاء وضع الضيف", "Exit Guest Mode"))
                    .font(WamdaTypography.font(
                        store.settings, size: 27, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                    .lineLimit(1)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 12)
                    .background(store.palette.surface)
                    .cornerRadius(14)
            }
            .buttonStyle(WamdaFocusButtonStyle(
                cornerRadius: 14, scale: 1.06))
            .focused($guestExitFocused)
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 18)
        .background(Color.black.opacity(0.85))
        .cornerRadius(18)
        .padding(.horizontal, 90)
        .padding(.bottom, 60)
        .focusSection()
    }

    // MARK: Layout insets

    /// Non-banner sections clear the overlay sidebar entirely.
    private var contentLeadingInset: CGFloat {
        store.settings.navigationStyle == .sidebar
            && !isBannerSection ? sidebarWidth : 0
    }

    /// Banner sections run full-bleed under the sidebar; their
    /// rows/text inset by this instead.
    private var bannerLeadingInset: CGFloat {
        store.settings.navigationStyle == .sidebar
            && isBannerSection ? sidebarWidth : 0
    }

    /// Non-banner sections clear the overlay top/minimal bar.
    private var contentTopInset: CGFloat {
        guard !isBannerSection else { return 0 }
        switch store.settings.navigationStyle {
        case .sidebar: return 0
        // 60 top margin + 76 bar + 32 breathing gap.
        case .topBar, .none: return 168
        }
    }

    @ViewBuilder
    private var content: some View {
        switch section {
        case .home:
            HomeView(initialFocusClaimed:
                        $homeInitialFocusClaimed)
        case .discover: DiscoverView()
        case .myList: MyListView()
        case .library: LibraryView()
        case .calendar: CalendarView()
        case .stats: StatsView()
        case .search: SearchView()
        case .settings: SettingsView()
        }
    }

    @ViewBuilder
    private var chrome: some View {
        switch store.settings.navigationStyle {
        case .sidebar:
            HStack(spacing: 0) {
                sidebar
                Spacer(minLength: 0)
            }
        case .topBar:
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
            }
        case .none:
            VStack(spacing: 0) {
                minimalBar
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: Sidebar (option in appearance settings)

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Profile at the top, app logo at the bottom.
            profileChip
                .padding(.bottom, 24)
            ForEach(AppSection.allCases) { item in
                navButton(item, showTitle: true)
            }
            Spacer()
            // Origin-style quick route to add-on management.
            addonsButton(showTitle: true)
            brand
                .padding(.top, 24)
        }
        // 90 leading safe margin, 60 top/bottom; the trailing
        // edge is the panel edge, so it keeps a tighter 36.
        .padding(.leading, 90)
        .padding(.trailing, 36)
        .padding(.vertical, 60)
        .frame(width: sidebarWidth)
        .frame(maxHeight: .infinity)
        // Translucent over the full-bleed banner: artwork shows
        // through, text stays readable on the material + scrim.
        .background(
            ZStack {
                Rectangle().fill(.ultraThinMaterial.opacity(0.62))
                LinearGradient(
                    colors: [Color.black.opacity(0.42),
                             Color.black.opacity(0.10)],
                    startPoint: .leading, endPoint: .trailing)
            })
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(width: 1)
        }
        .focusSection()
    }

    // MARK: Top bar (approved shape, item 40)
    //
    // «Wamda» wordmark top-left (press = Home), centered glass
    // pill navigation (اكتشف، قائمتي، مكتبتي، بحث، تقويم،
    // إحصائيات، الإعدادات، الإضافات — icons + labels, selected
    // item in its own inner pill), clock capsule top-right
    // (overlay above). Profile avatar sits beside the wordmark.
    // Physical left/right are fixed, so the bar itself is LTR;
    // the pill follows the UI language direction inside.

    private var topBar: some View {
        // Wordmark/profile left, glass pill centred in the free
        // space, clock corner reserved right. Centring in the
        // free space (not the full width) keeps the pill clear
        // of both clusters at 28pt labels in either language.
        HStack(spacing: 14) {
            wordmarkButton
            profileAvatarButton
            Spacer(minLength: 24)
            topPill
            Spacer(minLength: 24)
            // Reserve the clock capsule's corner.
            Color.clear.frame(
                width: store.settings.showClock ? 170 : 0,
                height: 1)
        }
        .frame(height: 76)
        .padding(.horizontal, 90)
        .padding(.top, 60)
        .environment(\.layoutDirection, .leftToRight)
        .focusSection()
    }

    private var topPill: some View {
        HStack(spacing: 4) {
            ForEach(AppSection.allCases.filter { $0 != .home }) {
                item in
                pillButton(item)
            }
            addonsPillButton
        }
        .padding(.horizontal, 10)
        .frame(height: 76)
        .background(
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial.opacity(0.72)))
        .overlay(
            Capsule(style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.45),
                                 Color.white.opacity(0.14)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    lineWidth: 1.5))
        .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
    }

    private func pillButton(_ item: AppSection) -> some View {
        Button {
            section = item
        } label: {
            NavPillLabel(
                symbol: item.symbol,
                title: item.title(store),
                isSelected: section == item,
                palette: store.palette,
                fontSize: pillFontSize,
                design: store.settings.fontChoice)
        }
        .buttonStyle(.plain)
        .focused($chromeFocus, equals: item.rawValue)
        .background {
            if item == .myList {
                MyListNavFrameReporter()
            }
        }
        .overlay {
            if item == .myList {
                Capsule(style: .continuous)
                    .stroke(store.palette.accent, lineWidth: 3)
                    .opacity(myListNavPulsing ? 0.95 : 0)
                    .allowsHitTesting(false)
            }
        }
        .scaleEffect(item == .myList && myListNavPulsing
                     ? 1.07 : 1.0)
    }

    private var addonsPillButton: some View {
        Button {
            store.requestedSettingsSection = "addons"
            section = .settings
        } label: {
            NavPillLabel(
                symbol: "puzzlepiece.extension.fill",
                title: store.tr("الإضافات", "Add-ons"),
                isSelected: false,
                palette: store.palette,
                fontSize: pillFontSize,
                design: store.settings.fontChoice)
        }
        .buttonStyle(.plain)
        .focused($chromeFocus, equals: "addons")
    }

    /// Pill labels are 28pt, with their text scale capped so
    /// 8 items always fit the 76-tall bar; the rest of the UI
    /// uses the full percent.
    private var pillFontSize: CGFloat {
        28 * min(max(store.settings.textScale, 0.9), 1.2)
    }

    /// Wordmark = Home button (الرئيسية is not in the pill).
    private var wordmarkButton: some View {
        Button {
            section = .home
        } label: {
            WordmarkLabel(isSelected: section == .home,
                          palette: store.palette,
                          fontChoice: store.settings.fontChoice)
        }
        .buttonStyle(.plain)
        .focused($chromeFocus, equals: "home")
        .accessibilityLabel(store.tr("الرئيسية", "Home"))
    }

    private var profileAvatarButton: some View {
        Button {
            showProfileSwitcher = true
        } label: {
            ProfileAvatarLabel(
                avatar: store.activeProfile.avatar,
                palette: store.palette)
        }
        .buttonStyle(.plain)
        .focused($chromeFocus, equals: "profile")
        .accessibilityLabel(store.isGuestMode
            ? store.tr("ضيف", "Guest")
            : store.activeProfile.name)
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
        .frame(height: 76)
        .padding(.horizontal, 90)
        .background(.ultraThinMaterial.opacity(0.45))
        .padding(.top, 60)
        .focusSection()
    }

    /// App logo: English wordmark only, no sparkle icon.
    private var brand: some View {
        Text("Wamda")
            .font(store.settings.fontChoice.font(
                size: 38, weight: .bold))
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
                palette: store.palette,
                fontChoice: store.settings.fontChoice,
                textScale: store.settings.textScale)
        }
        .buttonStyle(.plain)
        .focused($chromeFocus, equals: "profile")
    }

    private func addonsButton(showTitle: Bool) -> some View {
        Button {
            store.requestedSettingsSection = "addons"
            section = .settings
        } label: {
            NavButtonLabel(
                symbol: "puzzlepiece.extension.fill",
                title: showTitle
                    ? store.tr("الإضافات", "Add-ons") : nil,
                isSelected: false,
                palette: store.palette,
                fontSize: 28 * min(max(store.settings.textScale,
                                       0.9), 1.3),
                design: store.settings.fontChoice)
        }
        .buttonStyle(.plain)
        .focused($chromeFocus, equals: "addons")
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
                    * min(max(store.settings.textScale, 0.9), 1.3),
                design: store.settings.fontChoice,
                compact: compact)
        }
        .buttonStyle(.plain)
        .focused($chromeFocus, equals: item.rawValue)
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


// MARK: - Chrome labels
//
// One focus treatment everywhere: the palette's single accent
// ring over a subtle focus fill, focused item scales larger
// than its neighbours, no big white highlight box, and text
// never flips to the accent colour (accent = cursor only).
// Selected (current section) reads as bold primary text on a
// neutral pill/fill with a small accent indicator.

struct NavPillLabel: View {
    @Environment(\.isFocused) private var isFocused
    let symbol: String
    let title: String
    let isSelected: Bool
    let palette: ThemePalette
    let fontSize: CGFloat
    let design: FontChoice

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: fontSize * 0.9,
                              weight: .semibold))
            Text(title)
                .font(design.font(size: fontSize,
                                  weight: isSelected || isFocused
                                      ? .bold : .semibold))
                .lineLimit(1)
                // No fixedSize: at large text scales the label
                // compresses instead of pushing the pill into
                // the wordmark/clock clusters.
                .minimumScaleFactor(0.75)
        }
        .foregroundColor(palette.primaryText)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            Capsule(style: .continuous)
                .fill(isFocused ? palette.focusFillColor
                      : (isSelected
                         ? Color.white.opacity(0.14)
                         : Color.clear)))
        .overlay(
            Capsule(style: .continuous)
                .stroke(isFocused ? palette.focusRingColor
                        : Color.clear,
                        lineWidth: palette.focusBorderWidth))
        .scaleEffect(isFocused
                     ? max(palette.focusScale, 1.05) : 1.0)
        .animation(.easeOut(
            duration: palette.focusAnimationDuration),
            value: isFocused)
    }
}

/// «Wamda» wordmark button label (top-left, press = Home).
struct WordmarkLabel: View {
    @Environment(\.isFocused) private var isFocused
    let isSelected: Bool
    let palette: ThemePalette
    let fontChoice: FontChoice

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Wamda")
                .font(fontChoice.font(size: 38, weight: .bold))
                .tracking(1)
                .lineLimit(1)
                .fixedSize()
            Capsule()
                .fill(isSelected ? palette.accent : Color.clear)
                .frame(width: 44, height: 4)
        }
        .foregroundColor(palette.primaryText)
        .shadow(color: .black.opacity(0.45), radius: 10, y: 3)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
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
                     ? max(palette.focusScale, 1.05) : 1.0)
        .animation(.easeOut(
            duration: palette.focusAnimationDuration),
            value: isFocused)
    }
}

/// Avatar-only profile button for the top bar (name lives in the
/// profile switcher; the approved shape has no name chip).
struct ProfileAvatarLabel: View {
    @Environment(\.isFocused) private var isFocused
    let avatar: ProfileAvatar
    let palette: ThemePalette

    var body: some View {
        ProfileAvatarView(avatar: avatar, size: 52)
            .overlay(
                RoundedRectangle(cornerRadius: 14,
                                 style: .continuous)
                    .stroke(isFocused ? palette.focusRingColor
                            : Color.white.opacity(0.25),
                            lineWidth: isFocused
                                ? palette.focusBorderWidth : 1.5))
            .scaleEffect(isFocused
                         ? max(palette.focusScale, 1.05) : 1.0)
            .animation(.easeOut(
                duration: palette.focusAnimationDuration),
                value: isFocused)
    }
}

/// Sidebar/minimal-bar item.
struct NavButtonLabel: View {
    @Environment(\.isFocused) private var isFocused
    let symbol: String
    let title: String?
    let isSelected: Bool
    let palette: ThemePalette
    let fontSize: CGFloat
    let design: FontChoice
    var compact: Bool = false

    var body: some View {
        HStack(spacing: compact ? 8 : 14) {
            // Selected indicator: a small accent bar, so the
            // accent marks position without tinting the text.
            Capsule()
                .fill(isSelected ? palette.accent : Color.clear)
                .frame(width: 5, height: fontSize * 1.15)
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
        .font(design.font(size: fontSize,
                          weight: isSelected || isFocused
                              ? .bold : .regular))
        .foregroundColor(palette.primaryText)
        .padding(.horizontal, compact ? 16 : 22)
        .padding(.vertical, compact ? 10 : 14)
        .frame(maxWidth: title == nil || compact ? nil : .infinity,
               alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isFocused ? palette.focusFillColor
                      : (isSelected ? palette.surface
                         : Color.clear)))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(isFocused ? palette.focusRingColor
                        : Color.clear,
                        lineWidth: palette.focusBorderWidth))
        .scaleEffect(isFocused
                     ? max(palette.focusScale, 1.05) : 1.0)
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
    var fontChoice: FontChoice = .geezaPro
    var textScale: CGFloat = 1

    var body: some View {
        HStack(spacing: 12) {
            ProfileAvatarView(avatar: avatar, size: 48)
            Text(name)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 23))
        }
        .foregroundColor(palette.primaryText)
        .font(fontChoice.font(
            size: 27 * min(max(textScale, 0.9), 1.3),
            weight: isFocused ? .bold : .semibold))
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
                     ? max(palette.focusScale, 1.05) : 1.0)
        .animation(.easeOut(
            duration: palette.focusAnimationDuration),
            value: isFocused)
    }
}

/// Shared focus treatment for plain-style buttons/cards in Detail
/// and Browse: one accent ring + focused scale larger than
/// neighbours, nothing else, so focus never looks like two
/// cursors or a white box.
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
                         ? max(palette.focusScale, 1.05) : 1.0)
            .animation(.easeOut(
                duration: palette.focusAnimationDuration),
                value: isFocused)
    }
}
