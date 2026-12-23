import SwiftUI
import UIKit

/// Navigation sections, in EXACT bar order (RTL: first item
/// at the physical right of the pill, reading right-to-left):
/// الرئيسية، مسلسلات، أفلام، بحث، قائمتي، تقويم، إعدادات.
/// Nothing else sits in the top bar — إحصائيات was removed
/// (2026-12-22) and الإضافات lives in Settings (a shortcut
/// remains only in the sidebar/minimal styles). Discover
/// (اكتشف), Library (مكتبتي) and the old stats section are
/// gone; legacy requests for them land on Home. مسلسلات /
/// أفلام are real sections (CatalogTypeView below): every
/// bare-loadable series/movie catalog from the enabled
/// add-ons, as poster rows opening the normal detail page.
enum AppSection: String, CaseIterable, Identifiable {
    case home, series, movies, search, myList, calendar, settings
    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .series: return "tv.fill"
        case .movies: return "film.fill"
        case .search: return "magnifyingglass"
        case .myList: return "bookmark.fill"
        case .calendar: return "calendar"
        case .settings: return "gearshape.fill"
        }
    }

    @MainActor
    func title(_ store: AppStore) -> String {
        switch self {
        case .home: return store.tr("الرئيسية", "Home")
        case .series: return store.tr("مسلسلات", "Series")
        case .movies: return store.tr("أفلام", "Movies")
        case .search: return store.tr("بحث", "Search")
        case .myList: return store.tr("قائمتي", "My List")
        case .calendar: return store.tr("تقويم", "Calendar")
        case .settings: return store.tr("إعدادات", "Settings")
        }
    }
}

extension Notification.Name {
    /// RootView asks Home to take focus on its banner (splash
    /// finished on Home). Home claims it immediately when a
    /// banner is loaded, otherwise as soon as one appears.
    static let wamdaFocusHomeBanner =
        Notification.Name("wamda.focusHomeBanner")
    /// Home took focus (banner/poster/…): RootView resigns
    /// chrome focus so exactly ONE FocusState is non-nil.
    static let wamdaHomeClaimedFocus =
        Notification.Name("wamda.homeClaimedFocus")
    /// Chrome (or the launch profile picker) took focus:
    /// Home resigns its focus state. Two simultaneously
    /// non-nil FocusStates were the stuck-indicator bug:
    /// the engine moved, then the stale state snapped
    /// focus back to الرئيسية / the banner.
    static let wamdaResignHomeFocus =
        Notification.Name("wamda.resignHomeFocus")
    /// A title/detail page appeared / disappeared. DetailView
    /// posts these ITSELF, so the clock hides no matter which
    /// navigationDestination pushed it (Root, Home's platform
    /// page, Browse's pick page, similar titles, person
    /// works…) — a wrapper on Root's destination alone missed
    /// every destination registered inside a child view.
    static let wamdaDetailPageAppeared =
        Notification.Name("wamda.detailPageAppeared")
    static let wamdaDetailPageDisappeared =
        Notification.Name("wamda.detailPageDisappeared")
}


/// In-app crash breadcrumbs (2026-12-23, Rakan's request):
/// the last steps before an abnormal exit are persisted
/// synchronously (tiny UserDefaults keys, flushed with
/// synchronize() so they survive a crash) and shown in an
/// alert on the next launch. A clean background/exit clears
/// the running flag, so the alert only appears after a real
/// crash/kill while active. This replaces guessing at the
/// Settings/Add-ons exit: the final step names where it died.
enum CrashBreadcrumb {
    private static let runningKey = "wamda.crash.running"
    private static let stepsKey = "wamda.crash.steps"
    private static let versionKey = "wamda.crash.version"

    /// Call once at launch. Returns the previous run's steps
    /// if it ended abnormally, then starts a fresh trail.
    static func beginLaunch() -> String? {
        let defaults = UserDefaults.standard
        var report: String?
        if defaults.bool(forKey: runningKey),
           let steps = defaults.stringArray(forKey: stepsKey),
           !steps.isEmpty {
            let version = defaults.string(forKey: versionKey)
                ?? "?"
            report = "النسخة: " + version + "\n"
                + // Newest first, short list: the alert truncates
                // long text and hid the last step before the exit.
                steps.suffix(6).reversed().joined(separator: "\n")
        }
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        defaults.set(short + " (" + build + ")",
                     forKey: versionKey)
        defaults.set(true, forKey: runningKey)
        defaults.set([stamp() + " launch"], forKey: stepsKey)
        defaults.synchronize()
        NSSetUncaughtExceptionHandler { exception in
            CrashBreadcrumb.mark(
                "EXCEPTION " + exception.name.rawValue
                + " " + (exception.reason ?? ""))
        }
        return report
    }

    /// `sync: false` for high-frequency stage marks during
    /// mount: the set still lands in UserDefaults' in-memory
    /// cache and flushes periodically / on the next synced
    /// (press/section) mark, without a synchronize() disk
    /// flush inside every mount-stage update. Tradeoff: a
    /// hard crash in the narrow window before any flush may
    /// lose the last stage mark(s); press/section marks --
    /// the ones that name where the user was -- still sync.
    static func mark(_ step: String, sync: Bool = true) {
        // Diagnostic build: always flush so no stage is lost.
        let sync = true
        let defaults = UserDefaults.standard
        var steps = defaults.stringArray(forKey: stepsKey)
            ?? []
        steps.append(stamp() + " " + step)
        if steps.count > 14 {
            steps.removeFirst(steps.count - 14)
        }
        defaults.set(steps, forKey: stepsKey)
        if sync { defaults.synchronize() }
    }

    /// Normal background/exit: not a crash, don't report.
    static func markCleanExit() {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: runningKey)
        defaults.synchronize()
    }

    /// Foreground again after a clean background.
    static func markActive() {
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: runningKey)
        defaults.synchronize()
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date())
    }
}

/// The ONE focus treatment in the chrome and on Home:
/// frosted snowy glass blended with the theme accent — a
/// glass border whose lower edge carries the accent, a
/// theme-strength glow, and the theme's focus scale/motion.
/// (It used to hard-code white/3pt/0.18s, so theme and
/// accent changes were invisible on the cursor.) Never the
/// system white pill.
/// `scale == 1` opts out of scaling (full-screen banner,
/// whose info block scales instead of the artwork);
/// `glassBorder == false` opts out of the border where the
/// label already draws its own glass shape (nav capsules,
/// poster cards), so borders never double up.
struct WamdaScaleFocusButtonStyle: ButtonStyle {
    var scale: CGFloat = 1.06
    var cornerRadius: CGFloat = 18
    var glassBorder: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        ScaleFocusBody(configuration: configuration,
                       scale: scale,
                       cornerRadius: cornerRadius,
                       glassBorder: glassBorder)
    }

    private struct ScaleFocusBody: View {
        @EnvironmentObject private var store: AppStore
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration
        let scale: CGFloat
        let cornerRadius: CGFloat
        let glassBorder: Bool

        /// Call-site scale is a floor; the theme's own focus
        /// scale (Glass breathes, OLED barely moves) wins
        /// when larger. scale == 1 still opts out (banner).
        private var focusedScale: CGFloat {
            guard scale > 1 else { return 1 }
            return min(max(scale, store.palette.focusScale),
                       1.10)
        }

        var body: some View {
            configuration.label
                .focusEffectDisabled()
                .overlay {
                    if glassBorder {
                        RoundedRectangle(
                            cornerRadius: cornerRadius,
                            style: .continuous)
                            .stroke(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(
                                            isFocused ? 0.95 : 0),
                                        store.palette.focusRingColor
                                            .opacity(
                                                isFocused ? 0.85 : 0)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing),
                                lineWidth: isFocused
                                    ? store.palette.focusBorderWidth
                                    : 0)
                    }
                }
                .shadow(color: isFocused && glassBorder
                        ? store.palette.focusGlowColor : .clear,
                        radius: 16, y: 4)
                .scaleEffect(configuration.isPressed && scale > 1
                             ? 0.98
                             : (isFocused ? focusedScale : 1))
                .animation(.easeOut(
                    duration: store.palette
                        .focusAnimationDuration),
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
/// Screensaver idle clock. A reference box, NOT @State:
/// writing @State lastInteraction on every focus move
/// invalidated the whole RootView body (every section)
/// on each remote press — heavy with use and a direct
/// cause of cursor lag. Writes here publish nothing.
/// (Main-thread only by construction: RootView body/task.)
final class IdleTracker {
    private(set) var lastInteraction = Date()
    func note() { lastInteraction = Date() }
    var idleSeconds: TimeInterval {
        Date().timeIntervalSince(lastInteraction)
    }
}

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
    @State private var idle = IdleTracker()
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
    /// Home claims initial focus (hero banner) exactly once per
    /// launch; returning to Home from another section keeps
    /// focus in the chrome the user is navigating.
    @State private var homeInitialFocusClaimed = false
    /// Launch splash, shown once per launch when enabled in
    /// Appearance settings; any remote press skips it.
    @State private var splashDone = false
    /// «من يشاهد؟» launch profile picker (item 20): shown
    /// once per launch, right after the splash (or at launch
    /// when the splash is off), as a centred overlay with
    /// Home visible behind it.
    @State private var showLaunchProfilePicker = false
    @State private var launchProfilePickerShown = false
    @FocusState private var launchProfileFocus: String?
    /// Picker selection needed a PIN: land on Home once the
    /// PIN sheet resolves instead of stranding focus.
    @State private var pendingHomeFocusAfterPIN = false
    /// Home scrolled past the banner: the top bar, logo and
    /// clock fade OUT instead of covering posters mid-scroll
    /// (they return at the top of Home, and instantly when
    /// chrome focus is claimed). Reported by HomeView from
    /// its scroll offset / focused row; the sidebar style
    /// reserves its own inset and never fades.
    @State private var homeChromeFaded = false
    @State private var crashReport: String?
    @State private var crashChecked = false
    /// Title/detail page on screen: the clock hides there and
    /// ONLY there. A COUNT, not a Bool: similar titles stack
    /// a second DetailView over the first, and appear/
    /// disappear order across the push/pop is not guaranteed
    /// — a Bool set false by the covered page's disappear
    /// would resurrect the clock over the page still showing.
    @State private var detailPageCount = 0
    private var detailPageVisible: Bool { detailPageCount > 0 }

    private var chromeOpacity: Double {
        section == .home && homeChromeFaded
            && chromeFocus == nil
            && store.settings.navigationStyle != .sidebar
            ? 0 : 1
    }

    /// Home is the only full-bleed banner section.
    private var isBannerSection: Bool {
        section == .home
    }

    /// Identity of everything that paints the backdrop, so a
    /// theme/accent/background change cross-fades instead of
    /// snapping (and so the change is unmistakable).
    private var themeKey: String {
        let settings = store.settings
        return "\(settings.effectiveTheme().rawValue)"
            + "|\(settings.accentHexOrDefault)"
            + "|\(settings.backgroundHex ?? "")"
            + "|\(settings.oledExtraBlack)"
            + "|\(settings.oledBlackIntensity)"
    }

    private var themeBackground: some View {
        ZStack {
            LinearGradient(
                colors: store.palette.backgroundGradient,
                startPoint: .topLeading,
                endPoint: .bottomTrailing)
            RadialGradient(
                colors: [store.palette.accentWash, .clear],
                center: .top, startRadius: 40, endRadius: 1150)
            LinearGradient(
                colors: [.clear, Color.black.opacity(0.35)],
                startPoint: .center, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.45), value: themeKey)
    }

    /// Sidebar width, shared by the overlay and content insets.
    /// 360 = 90 leading safe margin + nav column + 36 trailing.
    private var sidebarWidth: CGFloat { 360 }

    // Split into layered computed views: one 500-line modifier
    // chain made Swift's type-checker time out (line ~846).
    // Each layer type-checks as its own expression; behaviour
    // and modifier order are unchanged.
    private var navigationRoot: some View {
        NavigationStack(path: $navPath) {
            ZStack {
                // Theme background, actually applied: the
                // palette gradient + accent wash. This used
                // to be hard-coded black over a black
                // ThemedBackgroundView, so every theme looked
                // identical. Dark/OLED stay near-black
                // (item 18); Glass/Cinematic/custom/OLED-
                // extra-black now visibly differ.
                themeBackground
                content
                    .padding(.leading, contentLeadingInset)
                    .padding(.top, contentTopInset)
                    .environment(\.wamdaLeadingChromeInset,
                                 bannerLeadingInset)
                // NO .focusSection() on the whole content:
                // its full-screen frame overlapped the chrome
                // section, so arrows from the nav pill were
                // captured by the content section (whose
                // remembered item was the banner under the
                // pill) and the nav indicator never moved.
                // Native geometry + the explicit banner
                // handoffs are the single focus model now.
                // Mid-scroll on Home the bar/logo fade away
                // (chromeOpacity) rather than covering the
                // posters passing underneath them.
                // Settings owns focus alone: chrome is removed
                // from the tree entirely there, not merely
                // disabled, so its focusSection cannot compete
                // during entry (entry crash). Menu exits.
                if section != .settings {
                    chrome
                        .opacity(chromeOpacity)
                        .allowsHitTesting(chromeOpacity > 0)
                        // Invisible chrome must not be a focus
                        // stop: opacity/hit-testing alone left
                        // the faded pill focusable, so arrows
                        // landed on an unseen item. Opacity is
                        // 0 only while chromeFocus is nil, so
                        // disabling never drops live focus.
                        .disabled(chromeOpacity == 0)
                        .accessibilityHidden(chromeOpacity == 0)
                        .animation(.easeInOut(duration: 0.35),
                                   value: chromeOpacity)
                }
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
                            // chrome item instead of dropping it
                            // (never in Settings, whose sidebar
                            // owns focus, or under the picker).
                            claimChromeFocus(section.rawValue)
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
                // No clock wrapper here: DetailView posts
                // wamdaDetailPageAppeared/Disappeared itself,
                // covering this destination AND the ones
                // Home/Browse register internally.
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
                    // Removed sections (discover/library/
                    // stats) land Home.
                    store.requestedAppSection = nil
                    let target: AppSection
                    switch requested {
                    case "discover", "library", "stats":
                        target = .home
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
                        CrashBreadcrumb.mark(
                            "root:enter-settings")
                    } else {
                        claimChromeFocus(target.rawValue)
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
                AttemptLimitedPINView(challenge: challenge)
                    .environmentObject(store)
            }
        }
    }

    private var rootWithOverlays: some View {
        navigationRoot
        // While the launch picker is up it is the ONLY focus
        // owner: the whole stack behind it is disabled (still
        // fully visible), so arrows can never wander into
        // Home/nav behind the overlay.
        .disabled(showLaunchProfilePicker)
        .onAppear {
            if !crashChecked {
                crashChecked = true
                crashReport = CrashBreadcrumb.beginLaunch()
            }
        }
        .onChange(of: section) { _, newSection in
            CrashBreadcrumb.mark("section:" + newSection.rawValue)
        }
        .alert(store.tr("خرج التطبيق فجأة آخر مرة",
                        "The app exited suddenly last time"),
               isPresented: Binding(
                get: {
                    // Never over the launch profile picker:
                    // alert + picker both claimed focus and
                    // the stack behind is disabled while the
                    // picker is up. The report waits until the
                    // picker has been shown and dismissed.
                    crashReport != nil
                        && (!store.settings.splashEnabled
                            || splashDone)
                        && launchProfilePickerShown
                        && !showLaunchProfilePicker
                },
                set: { if !$0 { crashReport = nil } })) {
            Button(store.tr("حسنًا", "OK"), role: .cancel) {
                crashReport = nil
                // Alert dismissal drops focus; hand it back
                // to Home/chrome once the alert is gone.
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.2) {
                    if section == .home {
                        focusHomeAfterLaunchPicker()
                    } else {
                        claimChromeFocus(section.rawValue)
                    }
                }
            }
        } message: {
            Text(crashReport ?? "")
        }
        .overlay(alignment: clockAlignment) {
            if store.settings.showClock, !detailPageVisible,
               !(store.cinemaModeActive && store.isPlaybackActive) {
                // minuteTick read: recompute effective theme hourly
                let _ = minuteTick
                // Extreme physical top-right corner (Rakan's
                // red dot), independent of RTL: force LTR
                // inside the clock container so يمين always
                // means the physical right. Small safe padding
                // only (40 top / 60 side in the top-bar style);
                // see clockHorizontalPadding/clockTopPadding
                // for the styles whose chrome owns that corner.
                clockView
                    .environment(\.layoutDirection, .leftToRight)
                    .padding(.horizontal, clockHorizontalPadding)
                    .padding(.top, clockTopPadding)
                    // Fixed overlay, never scrolls, never
                    // intercepts focus or presses (item 4).
                    // Fades with the top bar/logo mid-scroll
                    // on Home so it never covers a poster.
                    .opacity(chromeOpacity)
                    .animation(.easeInOut(duration: 0.35),
                               value: chromeOpacity)
                    .allowsHitTesting(false)
            }
        }
        // DetailView announces itself from ANY entry route;
        // the count keeps the clock hidden while any stacked
        // title page remains on screen.
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaDetailPageAppeared)) { _ in
            detailPageCount += 1
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaDetailPageDisappeared)) { _ in
            detailPageCount = max(0, detailPageCount - 1)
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
                    idle.note()
                    // After the splash: «من يشاهد؟» over Home
                    // (item 20), once per launch. Dismissing
                    // it lands focus on the Home banner.
                    presentLaunchProfilePicker()
                }
                .ignoresSafeArea()
            }
        }
        .overlay {
            if showLaunchProfilePicker {
                launchProfilePicker
                    .transition(.opacity)
            }
        }
    }

    private var rootWithLifecycle: some View {
        rootWithOverlays
        .onAppear {
            // Splash off: the picker still shows once, at
            // launch, over Home. Guarded so a later re-appear
            // (cover dismissal) never re-presents or yanks
            // focus.
            if !store.settings.splashEnabled {
                // Splash off must still complete the splash
                // gate: splashDone stayed false forever, so
                // screensaverAllowed never became true and
                // the screensaver never fired (splash-off bug).
                splashDone = true
                if !launchProfilePickerShown {
                    presentLaunchProfilePicker()
                }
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
                idle.note()
                // Focus restore: on Home, claiming the chrome
                // here stole focus from the poster/banner the
                // user left; Home's focus-loss watchdog now
                // restores that exact stop. Other sections
                // have no such owner, so land on their chrome
                // item (never the default first item).
                if section != .home {
                    claimChromeFocus(section.rawValue)
                }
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
                // Auto-theme boundary only needs a minute tick
                // (was every 10 s, recomputing the whole root).
                if ticks % 60 == 0 { minuteTick += 1 }
                if let focused = Self.currentFocusedItem() {
                    let id = ObjectIdentifier(focused)
                    if id != lastFocusedID {
                        lastFocusedID = id
                        idle.note()
                    }
                }
                let minutes = store.settings.screensaverMinutes
                if minutes <= 0 || screensaverActive
                    || !screensaverAllowed {
                    // Time in Settings/Search/playback/sheets
                    // must NOT count toward idle: it used to
                    // keep aging while the screensaver was
                    // blocked, then fire seconds after leaving
                    // Settings — ignoring the 2-minute setting.
                    idle.note()
                } else if idle.idleSeconds
                            >= Double(minutes) * 60 {
                    screensaverActive = true
                }
            }
        }
        // Every interaction surface resets the idle timer:
        // section switches, push/pop, playback start/stop,
        // sheets, guest mode, returning to the app.
        .onChange(of: section) { _, newSection in
            idle.note()
            // The user took control of navigation: Home must
            // not claim its launch focus later and yank focus
            // out of the chrome when they return.
            if newSection != .home {
                homeInitialFocusClaimed = true
                homeChromeFaded = false
            }
        }
        .onChange(of: navPath.count) { _, _ in
            idle.note()
        }
        .onChange(of: store.isPlaybackActive) { _, active in
            if active {
                screensaverActive = false
            }
            idle.note()
        }
        .onChange(of: showProfileSwitcher) { _, shown in
            idle.note()
            if !shown, navPath.isEmpty, section != .settings {
                // Sheet dismissal returns focus to the profile
                // button that opened it (guest-mode exit focus,
                // set on its own delay, still wins after this).
                // The top bar has no profile button (approved
                // reference shape; profile opens by long-press
                // on الرئيسية there), so it lands on the
                // current section's pill item instead of
                // dropping focus.
                claimChromeFocus(profileFocusTarget)
            }
        }
        .onChange(of: store.pinChallenge?.id) { _, challengeID in
            idle.note()
            if challengeID == nil, pendingHomeFocusAfterPIN {
                pendingHomeFocusAfterPIN = false
                focusHomeAfterLaunchPicker()
            } else if challengeID == nil,
                      navPath.isEmpty,
                      section != .settings,
                      !showLaunchProfilePicker {
                // PIN sheet resolved (success or cancel) from
                // the profile switcher: dismissal dropped
                // focus; restore it to the current section's
                // chrome item. Settings keeps its own focus
                // owner, so it is excluded.
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.2) {
                    // Re-check everything that may have
                    // changed during dismissal: a stale claim
                    // into Settings/the picker/a new PIN
                    // sheet steals its focus.
                    guard store.pinChallenge == nil,
                          section != .settings,
                          !showLaunchProfilePicker,
                          navPath.isEmpty else { return }
                    claimChromeFocus(section.rawValue)
                }
            }
        }
    }

    var body: some View {
        rootWithLifecycle
        .onChange(of: chromeFocus) { _, newValue in
            idle.note()
            // Stale-claim guard: chrome focus must never be
            // non-nil while Settings (sidebar owns focus) or
            // the launch picker is up, however it got set.
            if newValue != nil,
               section == .settings || showLaunchProfilePicker {
                chromeFocus = nil
                return
            }
            // Single focus owner: chrome took focus, Home
            // must resign its state (and vice versa below),
            // or the stale state snaps focus back.
            if newValue != nil {
                // Chrome is being navigated: it must be
                // visible, whatever Home last reported.
                homeChromeFaded = false
                NotificationCenter.default.post(
                    name: .wamdaResignHomeFocus, object: nil)
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaHomeClaimedFocus)) { _ in
            // Every Home focus move posts this; it is the
            // reliable activity signal for the screensaver
            // timer (the focused UIView identity is usually
            // the same hosting view across SwiftUI moves, so
            // polling it let the screensaver fire mid-use).
            idle.note()
            if chromeFocus != nil {
                chromeFocus = nil
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                idle.note()
            }
        }
        .onChange(of: store.settings.screensaverMinutes) {
            _, _ in idle.note()
        }
        .onChange(of: store.settings.splashEnabled) { _, enabled in
            if !enabled { splashDone = true }
        }
        .onChange(of: store.activeProfileID) { _, _ in
            idle.note()
            // Profile switch refilter: the screensaver pool
            // was published under the previous profile (an
            // adult pool must never play over a kids
            // profile). Clear it; Home/Browse republish
            // kids-filtered items for the new profile.
            store.publishHomeCatalogItems([])
            if screensaverActive { screensaverActive = false }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaFocusChrome)) { _ in
            // Banner move-up lands on the current section's
            // chrome item (الرئيسية on Home, in every style).
            idle.note()
            // Un-fade first, then claim focus next runloop,
            // after Home resigns its focus, so the two
            // FocusStates never fight and focus never lands
            // on an invisible pill item.
            guard section != .settings else { return }
            homeChromeFaded = false
            let targetSection = section
            DispatchQueue.main.async {
                // claimChromeFocus re-checks Settings entry
                // between the notification and this runloop.
                claimChromeFocus(targetSection.rawValue)
            }
        }
        .environment(\.layoutDirection, store.settings.language.layoutDirection)
        .preferredColorScheme(.dark)
    }

    /// Never mid-use: no screensaver during playback, over a
    /// sheet/PIN entry, or while the user is in Settings/Search
    /// (idle-on-a-setting must not yank them out — item 15).
    private var screensaverAllowed: Bool {
        (!store.settings.splashEnabled || splashDone)
            && navPath.isEmpty
            && !store.isPlaybackActive
            && !showLaunchProfilePicker
            && !showProfileSwitcher
            && store.pinChallenge == nil
            && store.externalPlaybackMessage == nil
            && section != .settings
            && section != .search
    }

    private func handleSectionExit() {
        section = .home
        claimChromeFocus("home")
    }

    /// The only way chrome focus is claimed: refuses while
    /// Settings' sidebar or the launch picker owns focus, or
    /// while the splash is still up, so a deferred/stale
    /// claim can never fight the real owner.
    private func claimChromeFocus(_ target: String) {
        guard section != .settings,
              !showLaunchProfilePicker,
              navPath.isEmpty,
              !store.settings.splashEnabled || splashDone
        else { return }
        chromeFocus = target
    }

    /// Where focus lands after profile/guest surfaces close:
    /// the profile button where one exists (sidebar/minimal),
    /// otherwise the current section's top-bar pill item.
    private var profileFocusTarget: String {
        "profile"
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

    /// The clock is FIXED at the physical top-right corner
    /// (item 4) in every chrome style and language — an
    /// overlay on the root, so it never scrolls with Home.
    /// Leading is the physical right under RTL.
    private var clockAlignment: Alignment {
        store.settings.language.layoutDirection == .rightToLeft
            ? .topLeading : .topTrailing
    }

    private var clockHorizontalPadding: CGFloat {
        // Extreme physical right with a small safe inset:
        // 60 from the corner in every style — except when
        // the sidebar itself owns that corner (RTL sidebar
        // sits on the right, profile chip at its top), where
        // the capsule insets past the sidebar instead of
        // covering the profile chip.
        guard store.settings.navigationStyle == .sidebar,
              store.settings.language.layoutDirection
                == .rightToLeft else {
            return 60
        }
        return sidebarWidth + 40
    }

    private var clockTopPadding: CGFloat {
        // Extreme top: 40 in the top-bar/sidebar styles (the
        // top bar reserves the capsule's corner, so nothing
        // sits under it there). The minimal bar runs its
        // icons/profile/brand across the whole top edge, so
        // there the capsule drops below it (60 + 76 + 20)
        // instead of overlapping them.
        switch store.settings.navigationStyle {
        case .topBar: return 36
        case .sidebar: return 40
        case .none: return 156
        }
    }

    /// Glassy capsule clock (Components.swift). It floats over
    /// hero/banner artwork and never intercepts focus or presses
    /// (allowsHitTesting off in the capsule).
    private var clockView: some View {
        ClockCapsuleView()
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
        // 36 top margin + 64 slim bar + 32 gap (topBar);
        // minimal keeps its taller inset.
        case .topBar: return 132
        case .none: return 168
        }
    }

    @ViewBuilder
    private var content: some View {
        switch section {
        case .home:
            HomeView(initialFocusClaimed:
                        $homeInitialFocusClaimed,
                     chromeFaded: $homeChromeFaded,
                     focusBlocked: showLaunchProfilePicker
                        || (store.settings.splashEnabled
                            && !splashDone),
                     deferHeavyLoad: store.settings.splashEnabled
                        && !splashDone)
        case .series:
            CatalogTypeView(catalogType: "series")
        case .movies:
            CatalogTypeView(catalogType: "movie")
        case .search: SearchView()
        case .myList: MyListView()
        case .calendar: CalendarView()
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
                Rectangle().fill(store.palette.accentWash)
                LinearGradient(
                    colors: [store.palette.background
                                .opacity(0.55),
                             store.palette.background
                                .opacity(0.15)],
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
    // Exactly: «Wamda» wordmark top-left (plain text, not a
    // focus stop), ONE centered frosted-glass pill with the
    // seven sections and nothing else — الرئيسية، مسلسلات،
    // أفلام، بحث، قائمتي، تقويم، إعدادات (no إحصائيات, no
    // Add-ons item — that lives in Settings),
    // icons + complete words, selected
    // item in its own lighter inner pill — and the clock
    // capsule top-right (overlay above), in the SAME glass
    // material as the pill (ultraThinMaterial + the clock's
    // exact stroke gradient/shadow). No avatar in this bar;
    // profile switching is a long-press on الرئيسية here (the
    // sidebar/minimal styles keep their profile chip). Focus
    // ONLY scales the item: no outline, no fill change.
    // Physical left/right are fixed, so the bar itself is LTR;
    // the pill follows the UI language direction inside (RTL:
    // الرئيسية at the pill's physical right, الإعدادات left).

    private var topBar: some View {
        // Wordmark left, glass pill centred in the free space,
        // clock corner reserved right. The reserve matches the
        // wordmark's width so the pill sits at screen centre,
        // and the spacers absorb any extra label width before
        // a word could ever be squeezed.
        HStack(spacing: 14) {
            // Model 2 (Rakan, 2026-12-23): NO logo at the
            // far left; slim pill, profile as a separate
            // circle right of the pill, clock far right.
            Spacer(minLength: 8)
            topPill
            profileCircle
            Spacer(minLength: 8)
            // Reserve the clock capsule's corner (capsule is
            // ~180 wide with its ص/م suffix; a narrower
            // reserve let it creep over the pill's spacer).
            Color.clear.frame(
                width: store.settings.showClock ? 180 : 0,
                height: 1)
        }
        .frame(minHeight: 64)
        .padding(.horizontal, 60)
        .padding(.top, 36)
        .environment(\.layoutDirection, .leftToRight)
        .focusSection()
    }

    private var topPill: some View {
        HStack(spacing: 2) {
            ForEach(AppSection.allCases) { item in
                pillButton(item)
            }
            // No Add-ons item in the top bar (Rakan,
            // 2026-12-22): add-on management lives in
            // Settings > Add-ons. The sidebar/minimal
            // styles keep their own addonsButton.
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 64)
        // The pill takes its full intrinsic width before the
        // spacers/wordmark/clock reserve give way, and is
        // never squeezed: labels stay complete words.
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
        // Same glass as ClockCapsuleView (Components.swift):
        // ultraThinMaterial, white 0.55->0.18 stroke, soft
        // shadow — pill and clock read as one material.
        .background(
            ZStack {
                Capsule(style: .continuous)
                    .fill(.ultraThinMaterial)
                Capsule(style: .continuous)
                    .fill(store.palette.accentWash)
                Capsule(style: .continuous)
                    .fill(store.palette.surface)
            })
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
                            store.activeProfile.name,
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
            CrashBreadcrumb.mark("press:" + item.rawValue)
            // Defer section swap out of the press/focus
            // transaction: synchronous Home teardown +
            // heavy Settings mount + chrome disable in one
            // update exited before Settings appeared
            // (breadcrumb press:settings, no section mark).
            DispatchQueue.main.async {
                if item == .settings { chromeFocus = nil }
                section = item
            }
        } label: {
            NavPillLabel(
                symbol: item.symbol,
                title: item.title(store),
                isSelected: section == item,
                fontSize: pillFontSize,
                design: store.settings.fontChoice)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1.06, glassBorder: false))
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

    /// Pill labels are 26pt, text scale capped at 1.02 so all
    /// seven complete words always fit beside the logo and
    /// the clock reserve in either language; the rest of the
    /// UI uses the full percent. Labels are fixed-size
    /// (never truncated).
    private var pillFontSize: CGFloat {
        24 * min(max(store.settings.textScale, 0.9), 1.02)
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
        .background(
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial.opacity(0.45))
                Rectangle().fill(store.palette.accentWash)
            })
        .padding(.top, 60)
        .focusSection()
    }

    /// App logo: the ONE shared lockup (Components.swift),
    /// same doorway mark as the home-screen icon.
    private var brand: some View {
        WamdaLogoView(size: 44)
    }

    private var profileChip: some View {
        Button {
            showProfileSwitcher = true
        } label: {
            ProfileChipLabel(
                avatar: store.activeProfile.avatar,
                name: store.activeProfile.name,
                palette: store.palette,
                fontChoice: store.settings.fontChoice,
                textScale: store.settings.textScale)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1.06, glassBorder: false))
        .focused($chromeFocus, equals: "profile")
    }

    /// Separate profile circle right of the pill (model 2).
    private var profileCircle: some View {
        Button {
            showProfileSwitcher = true
        } label: {
            ProfileAvatarView(
                avatar: store.activeProfile.avatar, size: 56)
                .overlay(Circle().stroke(
                    Color.white.opacity(0.55), lineWidth: 1.5))
                .shadow(color: .black.opacity(0.35),
                        radius: 12, y: 4)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1.08, glassBorder: false))
        .focused($chromeFocus, equals: "profile")
        .accessibilityLabel(store.activeProfile.name)
    }

    private func addonsButton(showTitle: Bool) -> some View {
        Button {
            CrashBreadcrumb.mark("press:addons")
            store.requestedSettingsSection = "addons"
            DispatchQueue.main.async {
                chromeFocus = nil
                section = .settings
            }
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
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1.06, glassBorder: false))
        .focused($chromeFocus, equals: "addons")
    }

    private func navButton(_ item: AppSection, showTitle: Bool,
                           compact: Bool = false) -> some View {
        Button {
            CrashBreadcrumb.mark("press:" + item.rawValue)
            // Defer section swap out of the press/focus
            // transaction: synchronous Home teardown +
            // heavy Settings mount + chrome disable in one
            // update exited before Settings appeared
            // (breadcrumb press:settings, no section mark).
            DispatchQueue.main.async {
                if item == .settings { chromeFocus = nil }
                section = item
            }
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
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1.06, glassBorder: false))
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

    // MARK: Launch profile picker «من يشاهد؟» (item 20)

    /// Present once per launch. Resigns every other focus
    /// owner first, then claims picker focus on the active
    /// profile next runloop (after the splash unmounts), so
    /// there is never a second non-nil FocusState fighting.
    private func presentLaunchProfilePicker() {
        guard !launchProfilePickerShown else { return }
        launchProfilePickerShown = true
        chromeFocus = nil
        NotificationCenter.default.post(
            name: .wamdaResignHomeFocus, object: nil)
        withAnimation(.easeInOut(duration: 0.35)) {
            showLaunchProfilePicker = true
        }
        claimLaunchProfileFocus(attempt: 0)
    }

    /// Assign picker focus, retrying while it has not stuck.
    /// The overlay mounts with an animation while the stack
    /// behind it flips to disabled; a single next-runloop
    /// assignment intermittently landed before the picker
    /// was focusable and was dropped, leaving NO focus owner
    /// (dead arrows over «من يشاهد؟»). Only re-assigns while
    /// focus is nil, so it never yanks a user move.
    private func claimLaunchProfileFocus(attempt: Int) {
        guard showLaunchProfilePicker, attempt < 12 else {
            return
        }
        if launchProfileFocus == nil {
            launchProfileFocus = uniqueLaunchProfiles.contains(
                where: { $0.id == store.activeProfileID })
                ? store.activeProfileID
                : (uniqueLaunchProfiles.first?.id ?? "cancel")
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.12) {
            guard showLaunchProfilePicker else { return }
            if launchProfileFocus == nil {
                claimLaunchProfileFocus(attempt: attempt + 1)
            }
        }
    }

    /// Centred overlay over Home (visible behind the dim):
    /// circular avatars + add-profile, frosted glass card,
    /// snowy-glass focus. Select dismisses to Home; Menu
    /// dismisses keeping the current profile.
    private var launchProfilePicker: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
            VStack(spacing: 40) {
                Text(store.tr("من يشاهد؟", "Who's Watching?"))
                    .font(WamdaTypography.displayFont(
                        store.settings, size: 64, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .fixedSize()
                // Centred row when it fits; scrolls only
                // when there are too many profiles.
                Group {
                    if uniqueLaunchProfiles.count <= 5 {
                        launchProfileRow
                    } else {
                        ScrollView(.horizontal,
                                   showsIndicators: false) {
                            launchProfileRow
                        }
                    }
                }
                .focusSection()
                Button {
                    dismissLaunchProfilePicker()
                } label: {
                    Text(store.tr("إلغاء", "Cancel"))
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 38)
                        .padding(.vertical, 16)
                        .frostedGlass(cornerRadius: 999,
                                      opacity: 0.55)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.06, cornerRadius: 999))
                .focused($launchProfileFocus, equals: "cancel")
            }
            .padding(.horizontal, 72)
            .padding(.vertical, 56)
            .padding(.horizontal, 90)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
        .onExitCommand { dismissLaunchProfilePicker() }
    }

    private var launchProfileRow: some View {
        HStack(alignment: .top, spacing: 36) {
                // Unique ids only: duplicate saved profiles
                // would duplicate focus ids in the picker.
                ForEach(uniqueLaunchProfiles) { profile in
                    Button {
                        selectLaunchProfile(profile)
                    } label: {
                        LaunchProfileChoiceLabel(
                            avatar: profile.avatar,
                            name: profile.name,
                            isActive: profile.id
                                == store.activeProfileID,
                            isKids: profile.isKidsProfile,
                            hasPIN: ProfileSecurity.hasPIN(
                                profileID: profile.id),
                            settings: store.settings)
                    }
                    .buttonStyle(
                        WamdaScaleFocusButtonStyle(
                            scale: 1.08,
                            glassBorder: false))
                    .focused($launchProfileFocus,
                             equals: profile.id)
                }
                Button {
                    addLaunchProfile()
                } label: {
                    LaunchProfileChoiceLabel(
                        avatar: nil,
                        name: store.tr("إضافة ملف",
                                       "Add Profile"),
                        isActive: false,
                        isKids: false,
                        hasPIN: false,
                        settings: store.settings)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.08, glassBorder: false))
                .focused($launchProfileFocus,
                         equals: "add-profile")
            }
        .padding(.horizontal, 24)
        .padding(.vertical, 24)
    }

    private var uniqueLaunchProfiles: [Profile] {
        var seen = Set<String>()
        return store.profiles.filter {
            seen.insert($0.id).inserted
        }
    }

    private func selectLaunchProfile(_ profile: Profile) {
        let targetID = profile.id
        dismissLaunchProfilePicker(focusHome: false)
        // Deferred: picker teardown (and a possible PIN
        // sheet) must not fight in one update.
        DispatchQueue.main.async {
            if targetID != store.activeProfileID {
                store.requestSwitchProfile(to: targetID)
            }
            if store.pinChallenge != nil {
                pendingHomeFocusAfterPIN = true
            } else {
                focusHomeAfterLaunchPicker()
            }
        }
    }

    private func addLaunchProfile() {
        let base = store.tr("ملف جديد", "New Profile")
        var name = base
        var suffix = 2
        while store.profiles.contains(
            where: { $0.name == name }) {
            name = "\(base) \(suffix)"
            suffix += 1
        }
        store.addProfile(name: name)
        // Never switch directly: from a kids profile (or to
        // a PIN profile) creating a profile was a PIN bypass
        // straight into a fresh adult profile. Route through
        // the same challenge as every other switch; cancelling
        // leaves the new profile unused, still locked out.
        dismissLaunchProfilePicker(focusHome: false)
        if let created = store.profiles.last {
            DispatchQueue.main.async {
                store.requestSwitchProfile(to: created.id)
                if store.pinChallenge != nil {
                    pendingHomeFocusAfterPIN = true
                } else {
                    focusHomeAfterLaunchPicker()
                }
            }
        } else {
            focusHomeAfterLaunchPicker()
        }
    }

    private func dismissLaunchProfilePicker(
        focusHome: Bool = true) {
        launchProfileFocus = nil
        withAnimation(.easeInOut(duration: 0.3)) {
            showLaunchProfilePicker = false
        }
        idle.note()
        if focusHome {
            focusHomeAfterLaunchPicker()
        }
    }

    /// Dismissal lands on the Home banner (Home claims it
    /// now or as soon as one loads), never in the nav pill.
    private func focusHomeAfterLaunchPicker() {
        guard !showLaunchProfilePicker else { return }
        if section == .home {
            // After the picker fade + disabled-flip settle;
            // claiming during the transition was dropped
            // intermittently and focus was stranded.
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.35) {
                NotificationCenter.default.post(
                    name: .wamdaFocusHomeBanner, object: nil)
            }
        } else {
            claimChromeFocus(section.rawValue)
        }
    }
}

/// One «من يشاهد؟» choice: big circular avatar (or a glass
/// plus circle for add-profile) + name, snowy-glass ring
/// and glow on focus, quiet white ring on the active one.
private struct LaunchProfileChoiceLabel: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.isFocused) private var isFocused
    let avatar: ProfileAvatar?
    let name: String
    let isActive: Bool
    let isKids: Bool
    let hasPIN: Bool
    let settings: CustomizationSettings

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                if let avatar {
                    ProfileAvatarView(avatar: avatar, size: 170)
                } else {
                    Circle()
                        .fill(.ultraThinMaterial.opacity(0.65))
                        .frame(width: 170, height: 170)
                        .overlay(
                            Circle().stroke(
                                Color.white.opacity(0.45),
                                lineWidth: 2))
                    Image(systemName: "plus")
                        .font(.system(size: 64, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
            .overlay(
                Circle().stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(
                                isFocused ? 0.98
                                    : (isActive ? 0.55 : 0)),
                            store.palette.focusRingColor.opacity(
                                isFocused ? 0.85
                                    : (isActive ? 0.25 : 0))],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    lineWidth: isFocused ? 5 : 3))
            .shadow(color: isFocused
                    ? store.palette.focusGlowColor : .clear,
                    radius: 22, y: 6)
            Text(name)
                .font(WamdaTypography.font(
                    settings, size: 32, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(1)
                .fixedSize()
            HStack(spacing: 10) {
                if isKids {
                    Image(systemName: "figure.child")
                }
                if hasPIN {
                    Image(systemName: "lock.fill")
                }
            }
            .font(.system(size: 23))
            .foregroundColor(Color.white.opacity(0.75))
            .frame(height: 28)
        }
        .padding(20)
        .animation(.easeOut(duration: 0.18), value: isFocused)
    }
}


// MARK: - Chrome labels
//
// ONE focus treatment everywhere (item 8): frosted snowy
// glass — translucent white fill, white border, soft white
// glow, scale. Never orange; text never recolours.
// Selected (current section) reads as bold white text on a
// lighter neutral pill/fill, exactly like the reference bar.
// Nav words are fixed-size: complete, never truncated.

struct NavPillLabel: View {
    @EnvironmentObject private var store: AppStore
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
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        // Frosted snowy glass focus (item 8): focused item
        // gets a translucent white glass fill + bright
        // white border + glow (scale comes from the button
        // style); selected keeps its quieter inner pill.
        // This moving glass capsule IS the nav indicator.
        // Icy glass cursor (reverted): white fill, white
        // outline, white glow. The accent-coloured outline
        // (palette.focusRingColor/focusFillColor) is gone
        // from the top bar specifically.
        .background(
            Capsule(style: .continuous)
                .fill(isFocused
                      ? Color.white.opacity(0.22)
                      : (isSelected
                         ? Color.white.opacity(0.14)
                         : Color.clear)))
        .overlay(
            Capsule(style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(
                                isFocused ? 0.98 : 0),
                            Color.white.opacity(
                                isFocused ? 0.45 : 0)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    lineWidth: isFocused ? 2.5 : 0))
        .shadow(color: isFocused
                ? Color.white.opacity(0.35) : .clear,
                radius: 14, y: 3)
        .animation(.easeOut(
            duration: store.palette.focusAnimationDuration),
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
            // Selected indicator: a small white bar (no
            // orange anywhere in the chrome, item 8).
            Capsule()
                .fill(isSelected
                      ? Color.white.opacity(0.9) : Color.clear)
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
                .fill(isFocused
                      ? palette.focusFillColor
                      : (isSelected
                         ? palette.surfaceElevated : Color.clear)))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(
                                isFocused ? 0.95 : 0),
                            palette.focusRingColor.opacity(
                                isFocused ? 0.85 : 0)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    lineWidth: isFocused
                        ? palette.focusBorderWidth * 0.7 : 0))
        .shadow(color: isFocused
                ? palette.focusGlowColor : .clear,
                radius: 14, y: 3)
        .animation(.easeOut(
            duration: palette.focusAnimationDuration),
                   value: isFocused)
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
        .background(
            Capsule(style: .continuous)
                .fill(isFocused
                      ? palette.focusFillColor : Color.clear))
        .overlay(
            Capsule(style: .continuous)
                .stroke(palette.focusRingColor.opacity(
                            isFocused ? 0.9 : 0),
                        lineWidth: isFocused
                            ? palette.focusBorderWidth * 0.7 : 0))
        .shadow(color: isFocused
                ? palette.focusGlowColor : .clear,
                radius: 14, y: 3)
        .animation(.easeOut(
            duration: palette.focusAnimationDuration),
                   value: isFocused)
    }
}

/// Shared focus treatment for plain-style buttons/cards in
/// Detail and Browse: frosted glass border carrying the
/// theme accent + theme glow/scale/motion.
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
                    .stroke(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(
                                    isFocused ? 0.95 : 0),
                                palette.focusRingColor.opacity(
                                    isFocused ? 0.85 : 0)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing),
                        lineWidth: isFocused
                            ? palette.focusBorderWidth : 0))
            .shadow(color: isFocused
                    ? palette.focusGlowColor : .clear,
                    radius: 16, y: 4)
            .scaleEffect(isFocused
                         ? max(1.06, palette.focusScale) : 1.0)
            .animation(.easeOut(
                duration: palette.focusAnimationDuration),
                       value: isFocused)
    }
}

// MARK: - مسلسلات / أفلام sections
//
// Real sections behind the top-bar مسلسلات and أفلام items:
// every bare-loadable catalog of that type from every enabled
// add-on, one poster row per catalog (catalog name, else the
// add-on's name), posters opening the normal detail page via
// the shared PosterRow. Catalogs that require an extra
// (genre/search/…) cannot load bare and are skipped — unless
// NO bare catalog of the type exists, in which case a
// genre-required catalog is loaded with its first declared
// genre option and labelled with it, rather than showing an
// empty section. Honest states throughout: no add-ons, still
// loading, loaded-but-empty (with retry + add-ons jump), and
// a fetch error only when nothing at all arrived.
struct CatalogTypeView: View {
    /// "series" or "movie" (the Stremio catalog type).
    let catalogType: String
    @EnvironmentObject private var store: AppStore
    @Environment(\.wamdaLeadingChromeInset)
    private var leadingChromeInset

    private struct Row: Identifiable {
        var id: String          // manifestURL|type|catalogID|extra
        var title: String
        var items: [MetaPreview]
    }

    @State private var rows: [Row] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var reloadToken = 0
    /// Last focused poster, restored on return from detail.
    @State private var lastFocusedItemID: String?
    @FocusState private var retryFocused: Bool

    private var isSeries: Bool { catalogType == "series" }
    private var heading: String {
        isSeries ? store.tr("مسلسلات", "Series")
                 : store.tr("أفلام", "Movies")
    }

    /// Catalog `type` spellings that mean this section. The
    /// fetch always uses the catalog's own declared type.
    private var acceptedTypes: Set<String> {
        isSeries ? ["series", "tv", "show"]
                 : ["movie", "film"]
    }

    /// Everything that can change the rows: add-on identity,
    /// enabled state, manifest name/version, and each
    /// catalog's type/id/name/extra (name/required/options).
    /// The old signature counted catalogs only, so a manifest
    /// refresh that renamed/retyped a catalog (or changed
    /// genre options) never reloaded. Kids filter state is
    /// included because rows are kids-filtered at load.
    private var loadSignature: String {
        var parts: [String] = [
            catalogType, String(reloadToken),
            store.activeProfileID,
            store.settings.language.rawValue,
            store.activeProfile.isKidsProfile ? "kids" : "adult",
            String(store.settings.kidsMaxCertification.rank)
        ]
        for addon in store.addons {
            parts.append(addon.manifestURL)
            parts.append(addon.isEnabled ? "1" : "0")
            parts.append(addon.manifest.id)
            parts.append(addon.manifest.name)
            parts.append(addon.manifest.version ?? "")
            for catalog in addon.manifest.catalogs ?? [] {
                parts.append(catalog.type)
                parts.append(catalog.id)
                parts.append(catalog.name ?? "")
                for extra in catalog.extra ?? [] {
                    parts.append(extra.name)
                    parts.append(
                        extra.isRequired == true ? "1" : "0")
                    parts.append(
                        (extra.options ?? [])
                            .joined(separator: "\u{1e}"))
                }
            }
        }
        return parts.joined(separator: "\u{1f}")
    }

    /// Arabic-script letter count, incl. Supplement /
    /// Extended-A / presentation forms (the old 0600-06FF
    /// only check missed those). Used to prefer the Arabic
    /// copy when a catalog repeats a title id.
    private static func arabicScore(_ text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            let v = Int(scalar.value)
            if (0x0620...0x064A).contains(v)
                || (0x066E...0x06D3).contains(v)
                || (0x0750...0x077F).contains(v)
                || (0x08A0...0x08FF).contains(v)
                || (0xFB50...0xFDFF).contains(v)
                || (0xFE70...0xFEFF).contains(v) {
                count += 1
            }
        }
        return count
    }

    /// Dedupe by id (duplicate poster/focus ids in a row),
    /// preferring the copy with more Arabic name/description.
    private static func dedupedItems(
        _ items: [MetaPreview]) -> [MetaPreview] {
        var order: [String] = []
        var byID: [String: MetaPreview] = [:]
        for item in items {
            if let existing = byID[item.id] {
                let oldScore = arabicScore(existing.name)
                    + arabicScore(existing.description ?? "")
                let newScore = arabicScore(item.name)
                    + arabicScore(item.description ?? "")
                if newScore > oldScore {
                    byID[item.id] = item
                }
            } else {
                order.append(item.id)
                byID[item.id] = item
            }
        }
        return order.compactMap { byID[$0] }
    }

    var body: some View {
        Group {
            if store.enabledAddons.isEmpty {
                VStack(spacing: 36) {
                    EmptyStateView(
                        symbol: isSeries ? "tv" : "film",
                        title: heading,
                        message: store.tr(
                            "لا توجد إضافات مفعّلة بعد — المحتوى يجي من إضافاتك. أضف إضافة وبتظهر كتالوجاتها هنا.",
                            "No enabled add-ons yet — content comes from your add-ons. Add one and its catalogs appear here."))
                    addonsButton
                }
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity)
                .padding(.leading, leadingChromeInset)
            } else if isLoading && rows.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity)
                    .padding(.leading, leadingChromeInset)
            } else if rows.isEmpty {
                VStack(alignment: .leading, spacing: 32) {
                    Text(heading)
                        .font(WamdaTypography.displayFont(
                            store.settings, size: 56,
                            weight: .bold))
                        .foregroundColor(
                            store.palette.primaryText)
                        .lineLimit(1)
                    Text(loadError ?? store.tr(
                        isSeries
                            ? "ما وصلت مسلسلات من إضافاتك بعد. تأكد أن الإضافة مفعّلة وفيها كتالوج مسلسلات، أو جرّب تحديثها من قسم الإضافات."
                            : "ما وصلت أفلام من إضافاتك بعد. تأكد أن الإضافة مفعّلة وفيها كتالوج أفلام، أو جرّب تحديثها من قسم الإضافات.",
                        isSeries
                            ? "No series arrived from your add-ons yet. Check the add-on is enabled and declares a series catalog, or refresh it in the Add-ons section."
                            : "No movies arrived from your add-ons yet. Check the add-on is enabled and declares a movie catalog, or refresh it in the Add-ons section."))
                        .font(WamdaTypography.font(
                            store.settings, size: 28))
                        .foregroundColor(
                            store.palette.secondaryText)
                        .lineLimit(4)
                        .fixedSize(horizontal: false,
                                   vertical: true)
                    HStack(spacing: 24) {
                        Button {
                            reloadToken += 1
                        } label: {
                            Label(store.tr("إعادة المحاولة",
                                           "Retry"),
                                  systemImage:
                                    "arrow.clockwise")
                                .font(WamdaTypography.font(
                                    store.settings, size: 28,
                                    weight: .bold))
                                .foregroundColor(
                                    store.palette.primaryText)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 34)
                                .padding(.vertical, 16)
                                .background(
                                    store.palette.surface)
                                .cornerRadius(16)
                        }
                        .buttonStyle(
                            WamdaScaleFocusButtonStyle(
                                scale: 1.06))
                        .focused($retryFocused)
                        addonsButton
                        Spacer(minLength: 0)
                    }
                }
                .padding(.leading,
                         90 + leadingChromeInset)
                .padding(.trailing, 90)
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity,
                       alignment: .topLeading)
                .focusSection()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading,
                               spacing: 36) {
                        Text(heading)
                            .font(WamdaTypography.displayFont(
                                store.settings, size: 56,
                                weight: .bold))
                            .foregroundColor(
                                store.palette.primaryText)
                            .lineLimit(1)
                            .padding(.leading,
                                     90 + leadingChromeInset)
                            .padding(.trailing, 90)
                        ForEach(rows) { row in
                            PosterRow(
                                title: row.title,
                                items: row.items,
                                onFocusItem: { item in
                                    if let item {
                                        lastFocusedItemID =
                                            item.id
                                    }
                                },
                                restoreFocusID:
                                    lastFocusedItemID)
                        }
                        if isLoading {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        }
                    }
                    .padding(.bottom, 60)
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                }
                .focusSection()
            }
        }
        .task(id: loadSignature) {
            await load()
        }
        .onChange(of: store.activeProfileID) { _, _ in
            // Refilter immediately: rows loaded under the
            // previous profile (adult titles) must not sit
            // on screen in a kids profile while refetching.
            rows = []
            lastFocusedItemID = nil
        }
    }

    private var addonsButton: some View {
        Button {
            CrashBreadcrumb.mark("press:addons-home")
            store.requestedSettingsSection = "addons"
            store.requestedAppSection = "settings"
        } label: {
            Label(store.tr("قسم الإضافات", "Add-ons"),
                  systemImage: "puzzlepiece.extension.fill")
                .font(WamdaTypography.font(
                    store.settings, size: 28, weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 34)
                .padding(.vertical, 16)
                .background(store.palette.surface)
                .cornerRadius(16)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.06))
    }

    private struct Job {
        var rowID: String
        var title: String
        var addon: InstalledAddon
        var type: String
        var catalogID: String
        var extra: [String: String]
        var order: Int
    }

    private func jobs() -> [Job] {
        var bare: [Job] = []
        var genreFallback: [Job] = []
        var order = 0
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? []
            where acceptedTypes.contains(
                catalog.type.lowercased()) {
                order += 1
                let baseTitle = catalog.name
                    ?? addon.manifest.name
                let required = (catalog.extra ?? []).filter {
                    $0.isRequired == true
                }
                if required.isEmpty {
                    bare.append(Job(
                        rowID: "\(addon.manifestURL)"
                            + "|\(catalog.type)|\(catalog.id)",
                        title: baseTitle, addon: addon,
                        type: catalog.type,
                        catalogID: catalog.id,
                        extra: [:], order: order))
                } else if required.count == 1,
                          let extra = required.first,
                          extra.name.lowercased() == "genre",
                          let option = extra.options?.first {
                    // Only used when no bare catalog of
                    // this type exists at all (see load).
                    genreFallback.append(Job(
                        rowID: "\(addon.manifestURL)"
                            + "|\(catalog.type)|\(catalog.id)"
                            + "|genre=\(option)",
                        title: "\(baseTitle) — \(option)",
                        addon: addon, type: catalog.type,
                        catalogID: catalog.id,
                        extra: [extra.name: option],
                        order: order))
                }
            }
        }
        // Duplicate row ids (same add-on installed twice, or
        // a manifest repeating a catalog) collapsed in the
        // collected dict and duplicated ForEach ids; first
        // declaration wins.
        var seen = Set<String>()
        let chosen = bare.isEmpty ? genreFallback : bare
        return chosen.filter { seen.insert($0.rowID).inserted }
    }

    /// Concurrent fetches (4 at a time), each row publishes
    /// as it lands in manifest order; a failed catalog keeps
    /// whatever it had and only surfaces an error when the
    /// whole section is empty.
    private func load() async {
        let jobs = jobs()
        guard !jobs.isEmpty else {
            rows = []
            isLoading = false
            return
        }
        isLoading = true
        loadError = nil
        // A superseded load must not clear the new load's
        // spinner or publish stale rows (task-id restart).
        defer { if !Task.isCancelled { isLoading = false } }
        let client = AddonClient(
            preferredLanguage:
                store.settings.language == .arabic
                    ? "ar" : "en")
        var collected: [String: Row] = [:]
        var firstError: String?
        await withTaskGroup(
            of: (Job, [MetaPreview]?, String?).self) { group in
            var iterator = jobs.makeIterator()
            func enqueueNext() {
                guard let job = iterator.next() else { return }
                group.addTask {
                    do {
                        let items = try await client.catalog(
                            addon: job.addon, type: job.type,
                            catalogID: job.catalogID,
                            extra: job.extra)
                        return (job, Array(items.prefix(60)),
                                nil)
                    } catch {
                        return (job, nil,
                                error.localizedDescription)
                    }
                }
            }
            for _ in 0..<min(4, jobs.count) { enqueueNext() }
            for await (job, items, error) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let items {
                    // Keep this section to its own type
                    // when the catalog labels items; a
                    // catalog that labels everything else
                    // is trusted as-is rather than blanked.
                    let typed = items.filter {
                        acceptedTypes.contains(
                            $0.type.lowercased())
                    }
                    let kept = Self.dedupedItems(
                        store.kidsFiltered(
                            typed.isEmpty ? items : typed))
                    if !kept.isEmpty {
                        collected[job.rowID] = Row(
                            id: job.rowID, title: job.title,
                            items: kept)
                    }
                } else if firstError == nil {
                    firstError = error
                }
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                // Manifest order, stable row identity.
                rows = jobs.compactMap {
                    collected[$0.rowID]
                }
                enqueueNext()
            }
        }
        if !Task.isCancelled, rows.isEmpty, let firstError {
            loadError = firstError
        }
    }
}

// MARK: - PIN entry with attempt limiting
//
// PINLockView's pad allowed unlimited guesses at a 4-digit
// PIN (10,000 combinations, no delay). This pad is the one
// RootView presents: 5 wrong attempts lock entry for 60 s,
// persisted in UserDefaults so dismissing/reopening the
// sheet (or relaunching) does not reset the count. Success
// clears the record. Verification itself is unchanged
// (store.verifyPINChallenge against the Keychain hashes).
private struct AttemptLimitedPINView: View {
    @EnvironmentObject private var store: AppStore
    let challenge: AppStore.PINChallenge
    @Environment(\.dismiss) private var dismiss

    @State private var pin = ""
    @State private var showError = false
    @State private var lockSecondsRemaining = 0
    /// Bumped on each failure to restart the ONE countdown
    /// task (task(id:) cancels the previous run). Spawning a
    /// fresh Task per failure stacked concurrent countdown
    /// loops all writing lockSecondsRemaining.
    @State private var countdownToken = 0
    @FocusState private var focusedDigit: String?

    private static let attemptsKey = "wamda.pinFailedAttempts"
    private static let lockUntilKey = "wamda.pinLockUntil"
    private static let maxAttempts = 5
    private static let lockDuration: TimeInterval = 60

    private var isLocked: Bool { lockSecondsRemaining > 0 }

    /// Attempts are per profile: failures record against
    /// every profile whose PIN this challenge accepts, and
    /// the lock reads the latest of theirs. One profile's
    /// failures never lock another profile's PIN (the old
    /// single global counter did). Keys match SettingsView's
    /// current-PIN gate ("<base>.<profileID>").
    private var profileIDs: [String] {
        var seen = Set<String>()
        return challenge.acceptedProfileIDs.filter {
            seen.insert($0).inserted
        }
    }

    private func cancel() {
        focusedDigit = nil
        // Only clear our own challenge: a stale sheet must
        // not cancel a newer challenge presented meanwhile.
        // RootView's pinChallenge onChange restores focus to
        // the chrome/Home after dismissal.
        if store.pinChallenge?.id == challenge.id {
            store.pinChallenge = nil
        }
        dismiss()
    }

    var body: some View {
        VStack(spacing: 36) {
            Image(systemName: isLocked
                  ? "lock.slash.fill" : "lock.fill")
                .font(.system(size: 64))
                .foregroundColor(Color.white)
            Text(store.tr(challenge.titleArabic,
                          challenge.titleEnglish))
                .font(.system(size: 52, weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .multilineTextAlignment(.center)
            HStack(spacing: 20) {
                ForEach(0..<4, id: \.self) { index in
                    Circle()
                        .fill(index < pin.count
                              ? Color.white
                              : Color.white.opacity(0.2))
                        .frame(width: 30, height: 30)
                }
            }
            if isLocked {
                Text(store.tr(
                    "محاولات كثيرة خاطئة — جرّب بعد \(lockSecondsRemaining) ثانية",
                    "Too many wrong attempts — try again in \(lockSecondsRemaining)s"))
                    .foregroundColor(.red)
                    .font(.system(size: 27, weight: .semibold))
            } else if showError {
                Text(store.tr(
                    "الرقم السري غير صحيح، جرّب مرة ثانية",
                    "Incorrect PIN, try again"))
                    .foregroundColor(.red)
                    .font(.system(size: 27))
            }
            VStack(spacing: 18) {
                ForEach([[1, 2, 3], [4, 5, 6], [7, 8, 9]],
                        id: \.self) { row in
                    HStack(spacing: 18) {
                        ForEach(row, id: \.self) { digit in
                            digitButton("\(digit)")
                        }
                    }
                }
                HStack(spacing: 18) {
                    Button {
                        pin = ""
                        showError = false
                    } label: {
                        Text(store.tr("مسح", "Clear"))
                            .frame(width: 150, height: 96)
                            .frostedGlass(cornerRadius: 18,
                                          opacity: 0.55)
                    }
                    .disabled(isLocked)
                    .opacity(isLocked ? 0.45 : 1)
                    digitButton("0")
                    // Cancel stays enabled while locked: the
                    // whole pad used to disable, trapping the
                    // user on a locked sheet for 60 s.
                    Button {
                        cancel()
                    } label: {
                        Text(store.tr("إلغاء", "Cancel"))
                            .frame(width: 150, height: 96)
                            .frostedGlass(cornerRadius: 18,
                                          opacity: 0.55)
                    }
                    .focused($focusedDigit, equals: "cancel")
                }
            }
            .font(.system(size: 34, weight: .semibold))
            .foregroundColor(store.palette.primaryText)
            .buttonStyle(WamdaScaleFocusButtonStyle(
                scale: 1.06, cornerRadius: 18))
        }
        .padding(.horizontal, 72)
        .padding(.vertical, 56)
        .frostedGlass(cornerRadius: 32, opacity: 0.72)
        .padding(.horizontal, 90)
        .padding(.vertical, 60)
        .defaultFocus($focusedDigit, "5")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .presentationBackground(.clear)
        .onExitCommand { cancel() }
        .onChange(of: isLocked) { _, locked in
            // Locking disables the focused digit, which would
            // drop focus entirely; park it on Cancel, and
            // return to the pad centre when the lock expires.
            focusedDigit = locked ? "cancel" : "5"
        }
        .task(id: countdownToken) {
            await refreshLockCountdown()
        }
    }

    private func digitButton(_ digit: String) -> some View {
        Button {
            guard !isLocked, pin.count < 4 else { return }
            pin += digit
            showError = false
            guard pin.count == 4 else { return }
            if store.verifyPINChallenge(pin) {
                Self.clearAttempts(profileIDs: profileIDs)
                focusedDigit = nil
                dismiss()
            } else {
                pin = ""
                showError = true
                Self.recordFailure(profileIDs: profileIDs)
                // Restart the single countdown task.
                countdownToken += 1
            }
        } label: {
            Text(digit)
                .frame(width: 150, height: 96)
                .frostedGlass(cornerRadius: 18, opacity: 0.55)
        }
        .focused($focusedDigit, equals: digit)
        .disabled(isLocked)
        .opacity(isLocked ? 0.45 : 1)
    }

    private static func recordFailure(profileIDs: [String]) {
        let defaults = UserDefaults.standard
        for profileID in profileIDs {
            let suffix = "." + profileID
            let attempts = defaults.integer(
                forKey: attemptsKey + suffix) + 1
            if attempts >= maxAttempts {
                defaults.set(
                    Date().addingTimeInterval(lockDuration)
                        .timeIntervalSince1970,
                    forKey: lockUntilKey + suffix)
                defaults.set(0, forKey: attemptsKey + suffix)
            } else {
                defaults.set(attempts,
                             forKey: attemptsKey + suffix)
            }
        }
    }

    private static func clearAttempts(profileIDs: [String]) {
        for profileID in profileIDs {
            UserDefaults.standard.removeObject(
                forKey: attemptsKey + "." + profileID)
            UserDefaults.standard.removeObject(
                forKey: lockUntilKey + "." + profileID)
        }
    }

    @MainActor
    private func refreshLockCountdown() async {
        while !Task.isCancelled {
            let until = profileIDs.map {
                UserDefaults.standard.double(
                    forKey: Self.lockUntilKey + "." + $0)
            }.max() ?? 0
            let remaining = Int(
                (until - Date().timeIntervalSince1970)
                    .rounded(.up))
            lockSecondsRemaining = max(remaining, 0)
            if remaining <= 0 { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}
