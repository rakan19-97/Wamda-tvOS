import SwiftUI
import UIKit

/// Navigation sections, in bar order (RTL: first item at the
/// physical right of the pill): الرئيسية (house icon)، قائمتي،
/// بحث، تقويم، إحصائيات، الإعدادات — plus الإضافات, which is a
/// shortcut into Settings and therefore not a section itself.
/// Discover (اكتشف) and Library (مكتبتي) were removed entirely
/// (2026-12-22); legacy requests for them land on Home.
enum AppSection: String, CaseIterable, Identifiable {
    case home, myList, search, calendar, stats, settings
    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .myList: return "bookmark.fill"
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
        case .myList: return store.tr("قائمتي", "My List")
        case .calendar: return store.tr("تقويم", "Calendar")
        case .stats: return store.tr("إحصائيات", "Statistics")
        case .search: return store.tr("بحث", "Search")
        case .settings: return store.tr("الإعدادات", "Settings")
        }
    }
}

extension Notification.Name {
    /// RootView asks Home to take focus on its banner (splash
    /// finished on Home). Home claims it immediately when a
    /// banner is loaded, otherwise as soon as one appears.
    static let wamdaFocusHomeBanner =
        Notification.Name("wamda.focusHomeBanner")
}

/// The ONE focus treatment in the chrome and on Home: the
/// focused element scales up slightly and nothing else changes
/// — no white/orange outline, no focus fill, no glow
/// (2026-12-22). `scale == 1` opts out (full-screen banner,
/// whose info block scales instead of the artwork).
struct WamdaScaleFocusButtonStyle: ButtonStyle {
    var scale: CGFloat = 1.06

    func makeBody(configuration: Configuration) -> some View {
        ScaleFocusBody(configuration: configuration, scale: scale)
    }

    private struct ScaleFocusBody: View {
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration
        let scale: CGFloat

        var body: some View {
            configuration.label
                .focusEffectDisabled()
                .scaleEffect(configuration.isPressed && scale > 1
                             ? 0.98 : (isFocused ? scale : 1))
                .animation(.easeOut(duration: 0.18),
                           value: isFocused)
                .animation(.easeOut(duration: 0.12),
                           value: configuration.isPressed)
        }
    }
}

/// Root shell: navigation chrome follows the user's customization
/// (top bar / sidebar / none), language drives RTL, theme drives
/// colors. Chrome OVERLAYS the content instead of sitting beside
/// it, so the Home hero banner is truly full-screen edge-to-edge
/// under a translucent sidebar or the glass top-bar pill.
/// Non-Home sections are inset clear of the chrome; Home insets
/// only its rows/text via `wamdaLeadingChromeInset`.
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
    /// lands (store.myListPulseCount) — scale only, no ring.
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

    /// Home is the only full-bleed banner section.
    private var isBannerSection: Bool {
        section == .home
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
                        .buttonStyle(WamdaScaleFocusButtonStyle(
                            scale: 1.05))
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
                guard let requested else { return }
                // Deferred one runloop: clearing the @Published
                // request, switching the section and assigning
                // focus synchronously inside onChange publishes
                // during the view/focus update that the press
                // started (the Settings/Add-ons entry crash).
                // The guard drops requests superseded meanwhile.
                DispatchQueue.main.async {
                    guard store.requestedAppSection == requested
                    else { return }
                    // Always clear, even for unknown values, so a
                    // stale request can never wedge future jumps.
                    // Removed sections (discover/library) land
                    // Home.
                    store.requestedAppSection = nil
                    let target: AppSection
                    switch requested {
                    case "discover", "library": target = .home
                    default:
                        guard let parsed =
                            AppSection(rawValue: requested)
                        else { return }
                        target = parsed
                    }
                    section = target
                    // Single focus owner on Settings/Add-ons
                    // entry: SettingsView's sidebar claims focus
                    // (deferred, in its onAppear). The chrome
                    // must NOT also claim it here -- re-aiming
                    // chromeFocus at the settings/addons pill in
                    // the same update fought that claim. Focus
                    // stays wherever the press left it until the
                    // sidebar takes it one runloop later.
                    // Other programmatic jumps remove the pressed
                    // button, so land focus on the matching
                    // chrome item instead of dropping it.
                    if target == .settings {
                        // Resign chrome focus so Settings'
                        // sidebar is the single focus owner.
                        chromeFocus = nil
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
                    // Launch lands on the Home banner, not in
                    // the nav pill: Home claims banner focus
                    // now, or as soon as a banner loads.
                    if section == .home {
                        // Next runloop turn, after the splash
                        // button has unmounted, so its focus
                        // teardown cannot override the claim.
                        DispatchQueue.main.async {
                            NotificationCenter.default.post(
                                name: .wamdaFocusHomeBanner,
                                object: nil)
                        }
                    } else {
                        chromeFocus = section.rawValue
                    }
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
        .onChange(of: section) { _, newSection in
            lastInteraction = Date()
            // The user took control of navigation: Home must
            // not claim its launch focus later and yank focus
            // out of the chrome when they return.
            if newSection != .home {
                homeInitialFocusClaimed = true
            }
        }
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
                // The top bar has no profile button (approved
                // reference shape; profile opens by long-press
                // on الرئيسية there), so it lands on the
                // current section's pill item instead of
                // dropping focus.
                chromeFocus = profileFocusTarget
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
            // Banner move-up lands on the current section's
            // chrome item (الرئيسية on Home, in every style).
            lastInteraction = Date()
            // Next runloop, after Home resigns its focus,
            // so the two FocusStates never fight.
            DispatchQueue.main.async {
                chromeFocus = section.rawValue
            }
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

    /// Where focus lands after profile/guest surfaces close:
    /// the profile button where one exists (sidebar/minimal),
    /// otherwise the current section's top-bar pill item.
    private var profileFocusTarget: String {
        store.settings.navigationStyle == .topBar
            ? section.rawValue : "profile"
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
    /// wordmark on the left; other chrome styles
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
            // Top bar sits at the 60 margin (widened pill);
            // minimal bar keeps the 90 margin.
            return store.settings.navigationStyle == .topBar
                ? 60 : 90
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
                // the profile/chrome item instead of dropping it.
                chromeFocus = profileFocusTarget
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
            .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.06))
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
        case .myList: MyListView()
        case .calendar: CalendarView()
        case .stats: StatsView()
        case .search: SearchView()
        case .settings:
            SettingsView(initialSection:
                (store.requestedSettingsSection == "addons"
                 || store.addons.isEmpty) ? .addons : .profiles)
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

    // MARK: Top bar (approved reference shape, 2026-12-22)
    //
    // Exactly the reference: «Wamda» wordmark top-left (plain
    // text, not a focus stop), ONE centered frosted-glass pill
    // — الرئيسية (house icon)، قائمتي، بحث، تقويم، إحصائيات،
    // الإعدادات، الإضافات, icons + complete words, selected
    // item in its own lighter inner pill — and the clock
    // capsule top-right (overlay above), in the SAME glass
    // material as the pill (ultraThinMaterial + the clock's
    // exact stroke gradient/shadow). No avatar in this bar;
    // profile switching is a long-press on الرئيسية here (the
    // sidebar/minimal styles keep their profile chip). Focus
    // ONLY scales the item: no outline, no fill change.
    // Physical left/right are fixed, so the bar itself is LTR;
    // the pill follows the UI language direction inside (RTL:
    // الرئيسية at the pill's physical right, الإضافات left).

    private var topBar: some View {
        // Wordmark left, glass pill centred in the free space,
        // clock corner reserved right. The reserve matches the
        // wordmark's width so the pill sits at screen centre,
        // and the spacers absorb any extra label width before
        // a word could ever be squeezed.
        HStack(spacing: 14) {
            brand
                .shadow(color: .black.opacity(0.45),
                        radius: 10, y: 3)
            Spacer(minLength: 8)
            topPill
            Spacer(minLength: 8)
            // Reserve the clock capsule's corner.
            Color.clear.frame(
                width: store.settings.showClock ? 150 : 0,
                height: 1)
        }
        .frame(minHeight: 76)
        .padding(.horizontal, 60)
        .padding(.top, 60)
        .environment(\.layoutDirection, .leftToRight)
        .focusSection()
    }

    private var topPill: some View {
        HStack(spacing: 2) {
            ForEach(AppSection.allCases) { item in
                pillButton(item)
            }
            addonsPillButton
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 76)
        // The pill takes its full intrinsic width before the
        // spacers/wordmark/clock reserve give way, and is
        // never squeezed: labels stay complete words.
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
        // Same glass as ClockCapsuleView (Components.swift):
        // ultraThinMaterial, white 0.55->0.18 stroke, soft
        // shadow — pill and clock read as one material.
        .background(
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial))
        .overlay(
            Capsule(style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.55),
                                 Color.white.opacity(0.18)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    lineWidth: 1.5))
        .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
    }

    @ViewBuilder
    private func pillButton(_ item: AppSection) -> some View {
        if item == .home {
            // The reference bar has no avatar; long-press on
            // الرئيسية is the profile-switcher route here.
            pillButtonBase(item)
                .contextMenu {
                    Button {
                        showProfileSwitcher = true
                    } label: {
                        Label(
                            store.isGuestMode
                                ? store.tr("ضيف", "Guest")
                                : store.activeProfile.name,
                            systemImage: "person.crop.circle")
                    }
                }
        } else {
            pillButtonBase(item)
        }
    }

    private func pillButtonBase(_ item: AppSection) -> some View {
        Button {
            // Settings claims its own sidebar focus on
            // appear; a still-set chromeFocus fought that
            // claim (two non-nil FocusStates, focus snaps
            // back). Resign chrome focus first.
            if item == .settings { chromeFocus = nil }
            section = item
        } label: {
            NavPillLabel(
                symbol: item.symbol,
                title: item.title(store),
                isSelected: section == item,
                fontSize: pillFontSize,
                design: store.settings.fontChoice)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
        .focused($chromeFocus, equals: item.rawValue)
        // Native focus only: left/right walk the pill,
        // down enters Home content by geometry. The old
        // onMoveCommand + chromeFocus assignment fought
        // Home's FocusState and the indicator never moved
        // (Rakan's video, 2026-12-22).
        .zIndex(chromeFocus == item.rawValue ? 1 : 0)
        .background {
            if item == .myList {
                MyListNavFrameReporter()
            }
        }
        // قائمتي arrival pulse: scale only, no ring.
        .scaleEffect(item == .myList && myListNavPulsing
                     ? 1.07 : 1.0)
    }

    private var addonsPillButton: some View {
        Button {
            store.requestedSettingsSection = "addons"
            chromeFocus = nil
            section = .settings
        } label: {
            NavPillLabel(
                symbol: "puzzlepiece.extension.fill",
                title: store.tr("الإضافات", "Add-ons"),
                isSelected: false,
                fontSize: pillFontSize,
                design: store.settings.fontChoice)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
        .focused($chromeFocus, equals: "addons")
        .zIndex(chromeFocus == "addons" ? 1 : 0)
    }

    /// Pill labels are 27pt, text scale capped at 1.05 so all
    /// seven complete words always fit the widened bar in
    /// either language; the rest of the UI uses the full
    /// percent. Labels are fixed-size (never truncated).
    private var pillFontSize: CGFloat {
        27 * min(max(store.settings.textScale, 0.9), 1.05)
    }

    private var minimalBar: some View {
        HStack(spacing: 20) {
            ForEach(AppSection.allCases) { item in
                navButton(item, showTitle: false)
            }
            addonsButton(showTitle: false)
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
    /// Logo lockup: golden doorway (بوابة الضوء) + bold
    /// Wamda, vertically centred with the nav pill.
    private var brand: some View {
        HStack(spacing: 14) {
            ZStack {
                UnevenRoundedRectangle(
                    topLeadingRadius: 24, bottomLeadingRadius: 6,
                    bottomTrailingRadius: 6, topTrailingRadius: 24,
                    style: .continuous)
                    .fill(LinearGradient(
                        colors: [Color(red: 0.98, green: 0.80,
                                       blue: 0.35),
                                 Color(red: 0.85, green: 0.55,
                                       blue: 0.12)],
                        startPoint: .top, endPoint: .bottom))
                UnevenRoundedRectangle(
                    topLeadingRadius: 17, bottomLeadingRadius: 4,
                    bottomTrailingRadius: 4, topTrailingRadius: 17,
                    style: .continuous)
                    .fill(Color(red: 0.10, green: 0.07, blue: 0.02))
                    .padding(6)
                Image(systemName: "play.fill")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(Color(red: 1.0, green: 0.85,
                                           blue: 0.45))
                    .offset(x: 2)
            }
            .frame(width: 46, height: 58)
            .shadow(color: Color(red: 0.95, green: 0.70,
                                 blue: 0.20).opacity(0.45),
                    radius: 12, y: 3)
            Text("Wamda")
                .font(store.settings.fontChoice.font(
                    size: 44, weight: .bold))
                .tracking(0.5)
                .foregroundColor(.white)
                .lineLimit(1)
                .fixedSize()
        }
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
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
        .focused($chromeFocus, equals: "profile")
    }

    private func addonsButton(showTitle: Bool) -> some View {
        Button {
            store.requestedSettingsSection = "addons"
            chromeFocus = nil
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
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
        .focused($chromeFocus, equals: "addons")
    }

    private func navButton(_ item: AppSection, showTitle: Bool,
                           compact: Bool = false) -> some View {
        Button {
            if item == .settings { chromeFocus = nil }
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
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.0))
        .focused($chromeFocus, equals: item.rawValue)
        // قائمتي only: report its frame as the fly-animation
        // target, and pulse (scale only, no ring) when a flown
        // poster lands on it.
        .background {
            if item == .myList {
                MyListNavFrameReporter()
            }
        }
        .scaleEffect(item == .myList && myListNavPulsing
                     ? 1.07 : 1.0)
    }
}


// MARK: - Chrome labels
//
// ONE focus treatment everywhere (2026-12-22): the focused
// item scales up and NOTHING else changes — no white/orange
// outline, no focus fill, no glow, text never recolours.
// Selected (current section) reads as bold white text on a
// lighter neutral pill/fill, exactly like the reference bar.
// Nav words are fixed-size: complete, never truncated.

struct NavPillLabel: View {
    @Environment(\.isFocused) private var isFocused
    let symbol: String
    let title: String
    let isSelected: Bool
    let fontSize: CGFloat
    let design: FontChoice

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: fontSize * 0.9,
                              weight: .semibold))
            Text(title)
                .font(design.font(size: fontSize,
                                  weight: isSelected
                                      ? .bold : .semibold))
                .lineLimit(1)
                // Complete word, always: no compression, no
                // truncation — the pill's spacers give way
                // long before a label could be squeezed.
                .fixedSize()
                .layoutPriority(1)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            Capsule(style: .continuous)
                .fill(isSelected
                      ? Color.white.opacity(0.16)
                      : Color.clear))
        .scaleEffect(isFocused ? 1.06 : 1.0)
        .animation(.easeOut(duration: 0.18), value: isFocused)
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
                    .fixedSize()
                if !compact {
                    Spacer(minLength: 0)
                }
            }
        }
        .font(design.font(size: fontSize,
                          weight: isSelected
                              ? .bold : .regular))
        .foregroundColor(palette.primaryText)
        .padding(.horizontal, compact ? 16 : 22)
        .padding(.vertical, compact ? 10 : 14)
        .frame(maxWidth: title == nil || compact ? nil : .infinity,
               alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isSelected ? palette.surface : Color.clear))
        .scaleEffect(isFocused ? 1.06 : 1.0)
        .animation(.easeOut(duration: 0.18), value: isFocused)
    }
}

/// Profile chip label (sidebar/minimal): scale-only focus.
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
                .fixedSize()
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 23))
        }
        .foregroundColor(palette.primaryText)
        .font(fontChoice.font(
            size: 27 * min(max(textScale, 0.9), 1.3),
            weight: .semibold))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .scaleEffect(isFocused ? 1.06 : 1.0)
        .animation(.easeOut(duration: 0.18), value: isFocused)
    }
}

/// Shared focus treatment for plain-style buttons/cards in
/// Detail and Browse: scale only — no outline anywhere.
/// (Name kept for its existing call sites; `palette` and
/// `cornerRadius` are now unused.)
struct AccentFocusRing<Content: View>: View {
    @Environment(\.isFocused) private var isFocused
    let palette: ThemePalette
    var cornerRadius: CGFloat = 18
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .scaleEffect(isFocused ? 1.06 : 1.0)
            .animation(.easeOut(duration: 0.18), value: isFocused)
    }
}
