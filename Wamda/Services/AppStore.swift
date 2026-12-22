import Combine
import Compression
import Foundation

/// قائمتي add/remove animation payload: the poster thumbnail,
/// where it starts (global frame of the source poster, if known),
/// and whether this was an add (fly to the nav item) or a
/// removal (subtle fade in place).
struct MyListFlightEvent: Identifiable {
    let id = UUID()
    let poster: String?
    let title: String
    let from: CGRect?
    let adding: Bool
}

/// Central app state: profiles (each with own settings/library/collections),
/// installed add-ons, and persistence. Settings mirror the active profile so
/// views can bind directly to `store.settings`.
@MainActor
final class AppStore: ObservableObject {
    @Published var profiles: [Profile] {
        didSet { persist() }
    }
    @Published var activeProfileID: String {
        didSet { persist() }
    }
    /// Mirror of the active profile's settings; writes flow back into it.
    @Published var settings: CustomizationSettings {
        didSet {
            // Rating-source toggles invalidate the ratings cache
            // immediately (item 33): a row cached while a source was
            // off must not hide it for days after switching it on.
            if oldValue.showIMDbRating != settings.showIMDbRating
                || oldValue.showTraktRating != settings.showTraktRating
                || oldValue.showTMDBRating != settings.showTMDBRating
                || oldValue.showRottenTomatoesRating
                    != settings.showRottenTomatoesRating
                || oldValue.showMetacriticRating
                    != settings.showMetacriticRating {
                RatingsService.clearCache()
            }
            if oldValue.language != settings.language {
                // Cached answers fetched in the old language
                // must not outlive the switch (Arabic-missing
                // titles were often just stale English cache).
                UserDefaults.standard.removeObject(
                    forKey: "wamda.arabicSubtitleCache")
                RatingsService.clearCache()
                TrailerService.clearCache()
                DiscoveryService.clearTrailerCache()
                homeCatalogItems = []
            }
            // Cinema-mode setting seeds the session flag
            // immediately (it used to stay dead until playback
            // started, and a profile switch/import never
            // re-seeded it at all).
            if oldValue.cinemaModeEnabled
                != settings.cinemaModeEnabled {
                cinemaModeActive = settings.cinemaModeEnabled
            }
            guard !isSwitchingProfile else { return }
            // Trakt toggles act now, not at next launch/pull
            // trigger: enabling sync pulls immediately.
            if (!oldValue.traktSyncEnabled
                    && settings.traktSyncEnabled)
                || (!oldValue.traktPullEnabled
                    && settings.traktPullEnabled
                    && settings.traktSyncEnabled) {
                Task { [weak self] in
                    await self?.trakt.pullSync(force: true)
                }
            }
            if let index = profiles.firstIndex(where: { $0.id == activeProfileID }) {
                // Avoid a persist loop: write through without re-triggering
                // profiles.didSet more than necessary.
                var updated = profiles
                updated[index].settings = settings
                profiles = updated
            }
            // Appearance changes flush NOW, not after the 0.4 s
            // coalesce: changing the theme and immediately
            // installing an update / killing the app used to
            // lose the change, which read as "themes never
            // change / settings reset after update".
            if oldValue.theme != settings.theme
                || oldValue.accentHex != settings.accentHex
                || oldValue.backgroundHex != settings.backgroundHex
                || oldValue.autoThemeEnabled
                    != settings.autoThemeEnabled
                || oldValue.dayTheme != settings.dayTheme
                || oldValue.eveningTheme != settings.eveningTheme
                || oldValue.oledExtraBlack != settings.oledExtraBlack
                || oldValue.language != settings.language
                || oldValue.navigationStyle
                    != settings.navigationStyle {
                flushPersistence(forceRotation: true)
            }
        }
    }
    @Published var addons: [InstalledAddon] {
        didSet { persist() }
    }
    /// Transient banner for external-player (Infuse) return callbacks.
    @Published var externalPlaybackMessage: String?
    /// Pending PIN challenge (profile switch / kids settings unlock).
    @Published var pinChallenge: PINChallenge?
    /// Deep-link target from Top Shelf (wamda://title/<type>/<id>).
    @Published var pendingDetail: MetaPreview?
    /// Session flag: settings unlocked from a kids profile via PIN.
    @Published var kidsSettingsUnlocked = false
    /// True while internal playback is on screen (screensaver gate).
    @Published var isPlaybackActive = false
    /// Guest mode removed (2026-12-22); flag kept permanently
    /// false for RootView compatibility. Nothing sets it.
    @Published var isGuestMode = false
    /// Cinema mode session state (settings toggle seeds it).
    @Published var cinemaModeActive = false
    /// Last user activity (focus move / tap / playback start) for
    /// the screensaver idle timer. Views call `noteUserActivity()`;
    /// RootView compares `idleSeconds` against
    /// `settings.screensaverMinutes`. Updates are throttled so
    /// focus churn does not republish constantly.
    private(set) var lastActivityAt = Date()
    /// One-shot navigation requests (onboarding "add add-on" button):
    /// RootView/SettingsView consume and clear these.
    @Published var requestedAppSection: String?
    @Published var requestedSettingsSection: String?
    /// Catalog items already loaded by Home/Discover (deduped,
    /// capped). The screensaver draws its posters from here so it
    /// shows the user's add-on catalogs, not just My List.
    @Published private(set) var homeCatalogItems: [MetaPreview] = []
    /// One-shot قائمتي add/remove animation event, consumed by
    /// `MyListFlightOverlay` (Components.swift) which RootView
    /// mounts above everything, including pushed detail pages.
    @Published var myListFlight: MyListFlightEvent?
    /// Bumped when a flown poster lands, so the قائمتي nav item
    /// can pulse its highlight (visible when chrome is on screen;
    /// the overlay also draws its own arrival ring, which shows
    /// even over a pushed detail page where chrome is covered).
    @Published var myListPulseCount = 0
    /// Last persistence failure, surfaced instead of silently
    /// pretending a write landed (nil when the last flush
    /// verified at least one durable copy of each payload).
    @Published private(set) var persistenceError: String?
    /// Last known global frame of the قائمتي nav item (sidebar /
    /// top bar / minimal bar). Plain storage, not @Published:
    /// it is written from layout and only read at toggle time,
    /// so publishing it would churn views for nothing. Persists
    /// while a detail page covers the chrome, so the flight
    /// still targets where قائمتي lives.
    private(set) var myListNavFrame: CGRect?
    /// Last known global frames of on-screen posters, keyed by
    /// meta ID, reported by PosterCard / the detail header.
    /// Same non-published rationale as above.
    private var posterFrames: [String: CGRect] = [:]

    func noteMyListNavFrame(_ frame: CGRect) {
        guard frame.width > 0, frame.height > 0 else { return }
        myListNavFrame = frame
    }

    func notePosterFrame(metaID: String, frame: CGRect) {
        guard frame.width > 0, frame.height > 0 else { return }
        if posterFrames.count > 400 {
            // Drop half instead of all: clearing everything
            // lost the flight source for the visible poster.
            for key in Array(posterFrames.keys.prefix(200)) {
                posterFrames.removeValue(forKey: key)
            }
        }
        posterFrames[metaID] = frame
    }

    /// Publish loaded catalog items for the screensaver. No-op when
    /// unchanged, so Home reloads don't churn observers.
    func publishHomeCatalogItems(_ items: [MetaPreview]) {
        var seen = Set<String>()
        let capped = Array(items.filter {
            seen.insert($0.id).inserted
        }.prefix(80))
        guard capped.map(\.id) != homeCatalogItems.map(\.id) else {
            return
        }
        homeCatalogItems = capped
    }

    /// Home rows for enabled add-on catalogs that have NO row config
    /// yet (e.g. add-ons that arrived via account sync, which never
    /// ran `ensureCatalogRows`, or rows lost from an old settings
    /// export). Without these, Home showed only Continue/My List —
    /// adding one movie to My List made it look like the whole Home
    /// was that single movie (bug 33). A row the user hid keeps its
    /// config, so hidden rows are never resurrected here.
    func synthesizedCatalogRows() -> [HomeRowConfig] {
        // Mutable: a manifest listing the same catalog twice
        // used to synthesize duplicate row IDs, and duplicate
        // ForEach IDs make rows/posters vanish intermittently.
        var configured = Set(settings.homeRows.map(\.id))
        var rows: [HomeRowConfig] = []
        for addon in enabledAddons {
            for catalog in addon.manifest.catalogs ?? [] {
                // Catalogs that require an extra (search/genre…)
                // cannot load bare; they belong to Discover/Search.
                let requiresExtra = catalog.extra?.contains {
                    $0.isRequired == true
                } ?? false
                if requiresExtra { continue }
                let rowID = "catalog|\(addon.manifestURL)"
                    + "|\(catalog.type)|\(catalog.id)"
                guard configured.insert(rowID).inserted else {
                    continue
                }
                rows.append(HomeRowConfig(
                    id: rowID, kind: .catalog,
                    title: catalog.name ?? addon.manifest.name,
                    addonManifestURL: addon.manifestURL,
                    catalogType: catalog.type,
                    catalogID: catalog.id))
            }
        }
        return rows
    }

    /// Trakt engine bridging Wamda <-> Trakt <-> Infuse progress.
    let trakt = TraktService.shared

    private var isSwitchingProfile = false
    private let defaults = UserDefaults.standard

    private enum Keys {
        // Stable keys — never rename: renaming orphans saved data.
        static let profiles = "wamda.profiles"
        static let profilesBackup = "wamda.profiles.backup"
        static let activeProfileID = "wamda.activeProfileID"
        static let activeProfileIDBackup =
            "wamda.activeProfileID.backup"
        static let addons = "wamda.addons"
        static let addonsBackup = "wamda.addons.backup"
        /// Tiny durable add-on identity list (URL + enabled).
        /// Full manifests are large and re-fetchable; this list
        /// is what must survive, so it lives in its own small
        /// key that can never blow the tvOS defaults budget.
        static let addonRefs = "wamda.addonRefs"
        static let schemaVersion = "wamda.persistenceSchemaVersion"
        // File copies. tvOS has NO writable Documents directory
        // and every local file is purgeable, so files are a
        // second copy only — never the sole backup (the old
        // Documents "backup" silently never existed on tvOS,
        // which is why a failed defaults write reset the app).
        static let profilesFile = "wamda-profiles.json"
        static let profilesBackupFile = "wamda-profiles.bak.json"
        static let addonsFile = "wamda-addons.json"
        static let addonsBackupFile = "wamda-addons.bak.json"
        // Legacy Documents backups (read-only migration source).
        static let legacyProfilesBackup = "wamda-backup-profiles.json"
        static let legacyAddonsBackup = "wamda-backup-addons.json"
        static let appGroupID = "group.com.rakan.wamda"
    }
    /// Current persistence schema; stamped on every flush.
    /// v3: compressed envelope + generation backup + add-on refs.
    static let persistenceSchemaVersion = 3
    /// tvOS UserDefaults is capped (~512 KB recommended for
    /// the whole domain): an oversized domain is purged / the
    /// write dropped, which presented as settings+add-ons
    /// resetting after an update. Per-payload and aggregate
    /// budgets live with `save(...)` below; larger payloads
    /// live in the file copies only.
    /// False until init finishes loading; persist() is a no-op
    /// before that, so defaults can never overwrite stored data.
    private var isPersistenceArmed = false
    private var persistTask: Task<Void, Never>?
    /// Keys whose stored bytes existed but decoded nowhere.
    /// Writes to a blocked key are refused while the in-memory
    /// value is still the fresh default, so an automatic
    /// launch-time persist can never overwrite recoverable
    /// data; the first real user change unblocks it (the raw
    /// bytes stay quarantined in Caches either way).
    private var blockedPersistenceKeys: Set<String> = []
    private var lastRotationAt: [String: Date] = [:]
    private var lastWrittenPayloads: [String: Data] = [:]

    /// Durable add-on identity (see Keys.addonRefs).
    private struct AddonRef: Codable {
        var manifestURL: String
        var isEnabled: Bool
    }

    init() {
        // Load order (v3): every candidate copy (defaults
        // primary + generation backup, Caches/App-Group file +
        // its backup, legacy Documents file) is decoded and
        // the NEWEST decodable one wins. Bytes that decode
        // nowhere are quarantined and the key is write-blocked
        // (see blockedPersistenceKeys) instead of being
        // overwritten by fresh defaults on the first persist.
        let profilesLoad = Self.loadPersisted(
            [Profile].self, key: Keys.profiles,
            backupKey: Keys.profilesBackup,
            fileName: Keys.profilesFile,
            backupFileName: Keys.profilesBackupFile,
            legacyFileName: Keys.legacyProfilesBackup)
        if profilesLoad.blocked {
            blockedPersistenceKeys.insert(Keys.profiles)
        }
        let storedProfiles = profilesLoad.value ?? []
        var seenProfileIDs: Set<String> = []
        let uniqueProfiles = storedProfiles.filter {
            seenProfileIDs.insert($0.id).inserted
        }
        var loadedProfiles = uniqueProfiles.isEmpty
            ? [Profile(name: "راكان")]
            : uniqueProfiles
        // Migration: profiles saved before built-in avatars all decode to
        // the same default avatar. Re-assign duplicates automatically so
        // every profile gets its own picture (first one keeps its avatar).
        var seenAvatarIDs: Set<String> = []
        for index in loadedProfiles.indices {
            let avatarID = loadedProfiles[index].avatarID
            if seenAvatarIDs.contains(avatarID) {
                let replacement = ProfileAvatars.nextUnused(usedIDs: seenAvatarIDs)
                loadedProfiles[index].avatarID = replacement.id
                loadedProfiles[index].avatarSymbol = replacement.symbol
            }
            seenAvatarIDs.insert(loadedProfiles[index].avatarID)
        }
        let loadedActive = defaults.string(
            forKey: Keys.activeProfileID)
            ?? defaults.string(forKey: Keys.activeProfileIDBackup)
        let active = loadedProfiles.first { $0.id == loadedActive } ?? loadedProfiles[0]

        // Assign backing values directly to avoid didSet during init.
        self.profiles = loadedProfiles
        self.activeProfileID = active.id
        self.settings = active.settings
        let addonsLoad = Self.loadPersisted(
            [InstalledAddon].self, key: Keys.addons,
            backupKey: Keys.addonsBackup,
            fileName: Keys.addonsFile,
            backupFileName: Keys.addonsBackupFile,
            legacyFileName: Keys.legacyAddonsBackup)
        if addonsLoad.blocked {
            blockedPersistenceKeys.insert(Keys.addons)
        }
        var seenAddonURLs: Set<String> = []
        var loadedAddons = (addonsLoad.value ?? []).filter {
            !$0.manifestURL.isEmpty
                && seenAddonURLs.insert($0.manifestURL).inserted
        }
        // Merge the durable refs list: any add-on whose full
        // manifest blob was lost (defaults purge / file purge)
        // comes back as a placeholder and its manifest is
        // re-fetched below — the add-on itself never vanishes.
        let refs = Self.loadAddonRefs()
        for ref in refs
        where !ref.manifestURL.isEmpty
            && seenAddonURLs.insert(ref.manifestURL).inserted {
            loadedAddons.append(InstalledAddon(
                manifestURL: ref.manifestURL,
                manifest: AddonManifest(id: "", name: "Add-on"),
                isEnabled: ref.isEnabled))
        }
        // A ref also carries the newest enabled flag.
        for index in loadedAddons.indices {
            if let ref = refs.first(where: {
                $0.manifestURL == loadedAddons[index].manifestURL
            }) {
                loadedAddons[index].isEnabled = ref.isEnabled
            }
        }
        self.addons = Array(loadedAddons.prefix(100))
        // Prune/dedupe whatever history accumulated (Trakt
        // watched pulls, progress dicts, collections) before
        // it is re-encoded on the first flush.
        self.profiles = loadedProfiles.map {
            Self.prunedProfile($0)
        }
        if let active = self.profiles.first(where: {
            $0.id == active.id
        }) {
            self.settings = active.settings
        }
        self.cinemaModeActive = self.settings.cinemaModeEnabled
        trakt.store = self
        // Persistence arms only after a successful load; didSet
        // during init/migration can never write defaults over the
        // stored data (item 16).
        isPersistenceArmed = true
        // Home rows for every enabled add-on, every profile
        // (item 18): rows used to be created only for the profile
        // active at import time, so switching profile (or an
        // add-on arriving via account sync) left Home rowless.
        refreshCatalogRows()
        lastActivityAt = Date()
        // Protect the tvOS defaults budget: the ratings /
        // subtitle caches also live in UserDefaults and can
        // grow to hundreds of KB, pushing the whole domain
        // over the cap so profiles/add-ons stop persisting.
        // They are pure caches — evict when oversized.
        for cacheKey in ["wamda.ratingsCache",
                         "wamda.arabicSubtitleCache"] {
            if let data = defaults.data(forKey: cacheKey),
               data.count > 120_000 {
                defaults.removeObject(forKey: cacheKey)
            }
        }
        // Re-fetch manifests: placeholders restored from refs
        // AND every installed add-on (a cached manifest never
        // refreshed, so catalog/resource/language changes on
        // the add-on side never reached the app).
        Task { @MainActor [weak self] in
            await self?.refreshAddonManifests()
        }
        // The shelf may still show a previous session/profile's
        // items; republish the active profile's list now.
        publishTopShelf(force: true)
    }

    /// Add-on client speaking the active profile's language.
    /// Call sites used to build `AddonClient()` bare, whose
    /// default is Arabic regardless of the UI language.
    var addonClient: AddonClient {
        AddonClient(preferredLanguage:
            settings.language == .arabic ? "ar" : "en")
    }

    /// Background manifest refresh for every installed add-on
    /// (once per launch): placeholders restored from refs get
    /// their manifest back, and stale cached manifests pick up
    /// catalog/resource/language changes. Failures keep the
    /// cached manifest — an add-on being down at launch never
    /// drops or disables it. Enabled flags are preserved.
    private func refreshAddonManifests() async {
        guard !addons.isEmpty else { return }
        let client = addonClient
        let targets = addons
        let fetched = await withTaskGroup(
            of: (String, AddonManifest?).self
        ) { group in
            for target in targets {
                group.addTask {
                    (target.manifestURL,
                     try? await client.fetchManifest(
                        manifestURL: target.manifestURL))
                }
            }
            var collected: [(String, AddonManifest?)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        var changed = false
        for (url, manifest) in fetched {
            guard let manifest,
                  let index = addons.firstIndex(where: {
                      $0.manifestURL == url
                  }),
                  addons[index].manifest != manifest
            else { continue }
            addons[index].manifest = manifest
            changed = true
        }
        if changed {
            refreshCatalogRows()
            flushPersistence(forceRotation: true)
        }
    }

    var activeProfile: Profile {
        // Never subscript: an empty/corrupt profiles array must
        // degrade to a fresh profile, not trap (Settings entry
        // reads activeProfile first thing).
        profiles.first { $0.id == activeProfileID }
            ?? profiles.first
            ?? Profile(name: "راكان")
    }

    var palette: ThemePalette { ThemePalette(settings: settings) }

    var enabledAddons: [InstalledAddon] { addons.filter { $0.isEnabled } }

    // MARK: Profiles

    func switchProfile(to id: String) {
        guard id != activeProfileID,
              let profile = profiles.first(where: { $0.id == id })
        else { return }
        // Land the outgoing profile's pending writes first.
        flushPersistence(forceRotation: true)
        isSwitchingProfile = true
        kidsSettingsUnlocked = false
        activeProfileID = id
        settings = profile.settings
        isSwitchingProfile = false
        cinemaModeActive = settings.cinemaModeEnabled
        // Per-profile transient state must not leak across:
        // catalog cache (kids/language filtering), poster
        // frames, flight animation, Top Shelf contents.
        homeCatalogItems = []
        posterFrames.removeAll()
        myListFlight = nil
        trakt.profileDidSwitch()
        refreshCatalogRows()
        noteUserActivity()
        flushPersistence(forceRotation: true)
        publishTopShelf(force: true)
        if settings.traktSyncEnabled {
            Task { [weak self] in
                await self?.trakt.pullSync(force: true)
            }
        }
    }

    /// Settings of a specific profile (Trakt gates/merges are
    /// attributed to the originating profile, not the active
    /// one at completion time).
    func profileSettings(id: String) -> CustomizationSettings? {
        profiles.first { $0.id == id }?.settings
    }

    func setTraktSyncEnabled(_ enabled: Bool, profileID: String) {
        updateProfile(id: profileID) { profile in
            profile.settings.traktSyncEnabled = enabled
        }
        if profileID == activeProfileID,
           settings.traktSyncEnabled != enabled {
            settings.traktSyncEnabled = enabled
        }
    }

    func addProfile(name: String) {
        let trimmed = String(name.trimmingCharacters(
            in: .whitespaces).prefix(40))
        guard !trimmed.isEmpty, profiles.count < 12 else { return }
        // Auto-assign the next unused built-in avatar (صور تلقائية).
        let used = Set(profiles.map { $0.avatarID })
        let avatar = ProfileAvatars.nextUnused(usedIDs: used)
        profiles.append(Profile(name: trimmed, avatarID: avatar.id))
        flushPersistence(forceRotation: true)
    }

    func setAvatar(profileID: String, avatarID: String) {
        guard let index = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        var updated = profiles
        updated[index].avatarID = avatarID
        updated[index].avatarSymbol = ProfileAvatars.avatar(id: avatarID).symbol
        profiles = updated
    }

    /// Handle wamda://success / wamda://error returns from Infuse
    /// (x-callback-url). Infuse scrobbles to Trakt itself, so on return
    /// we pull Trakt playback/watched and Wamda reflects what was
    /// watched in Infuse (same Trakt account required in both apps;
    /// two-way sync inside Infuse needs Infuse Pro).
    func handleExternalCallback(_ url: URL) {
        guard url.scheme == "wamda" else { return }
        // Top Shelf deep link: wamda://title/<type>/<metaID>
        if url.host == "title" {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 2,
               parts[0] == "movie" || parts[0] == "series" {
                let metaID = parts.dropFirst().joined(separator: "/")
                    .removingPercentEncoding ?? parts[1]
                // Reuse library/watchlist/continue metadata when known.
                let known = (activeProfile.library
                    + activeProfile.watchlist)
                    .first { $0.metaID == metaID }
                let continueItem = activeProfile.continueItems
                    .first { $0.metaID == metaID }
                pendingDetail = MetaPreview(
                    id: metaID, type: parts[0],
                    name: known?.name ?? continueItem?.name ?? metaID,
                    poster: known?.poster ?? continueItem?.poster)
            }
            return
        }
        switch url.host {
        case "success":
            externalPlaybackMessage = trakt.isConnected
                ? tr("رجعت من Infuse — جارٍ تحديث تقدّم المشاهدة من Trakt…",
                     "Back from Infuse — refreshing progress from Trakt…")
                : tr("رجعت من Infuse. اربط Trakt في قسم المزامنة عشان تقدّم Infuse ينعكس على Wamda.",
                     "Back from Infuse. Connect Trakt in the Sync section so Infuse progress reflects in Wamda.")
            Task { await trakt.pullSync(force: true) }
        case "error":
            externalPlaybackMessage = tr(
                "Infuse ما قدر يشغّل هذا الرابط. جرّب مشغّل Wamda الداخلي.",
                "Infuse could not play this stream. Try Wamda's built-in player.")
        default:
            break
        }
    }

    // MARK: Profile PIN lock & kids mode

    struct PINChallenge: Identifiable {
        enum Purpose {
            case switchProfile(String)
            case unlockSettings
        }
        var id = UUID().uuidString
        var purpose: Purpose
        /// Profiles whose PIN is accepted for this challenge.
        var acceptedProfileIDs: [String]
        var titleArabic: String
        var titleEnglish: String
    }

    /// Profiles that can unlock leaving a kids profile / its settings:
    /// any non-kids profile with a PIN, plus the kids profile's own.
    private func parentPINProfileIDs() -> [String] {
        profiles.filter {
            ProfileSecurity.hasPIN(profileID: $0.id)
                && (!$0.isKidsProfile || $0.id == activeProfileID)
        }.map { $0.id }
    }

    var anyPINSet: Bool {
        profiles.contains { ProfileSecurity.hasPIN(profileID: $0.id) }
    }

    /// Switch profiles respecting PIN locks and kids mode. Presents a
    /// PIN challenge when needed instead of switching immediately.
    func requestSwitchProfile(to id: String) {
        guard id != activeProfileID,
              let target = profiles.first(where: { $0.id == id })
        else { return }
        if activeProfile.isKidsProfile {
            let accepted = parentPINProfileIDs()
            if !accepted.isEmpty {
                pinChallenge = PINChallenge(
                    purpose: .switchProfile(id),
                    acceptedProfileIDs: accepted,
                    titleArabic: "أدخل الرقم السري للخروج من ملف الأطفال",
                    titleEnglish: "Enter PIN to leave the kids profile")
                return
            }
        }
        if ProfileSecurity.hasPIN(profileID: target.id) {
            pinChallenge = PINChallenge(
                purpose: .switchProfile(id),
                acceptedProfileIDs: [target.id],
                titleArabic: "أدخل الرقم السري لملف \(target.name)",
                titleEnglish: "Enter PIN for \(target.name)")
            return
        }
        switchProfile(to: id)
    }

    /// Gate Settings from a kids profile behind a parent PIN.
    func requestUnlockSettings() {
        let accepted = parentPINProfileIDs()
        guard !accepted.isEmpty else {
            // No PIN anywhere: do not lock the user out.
            kidsSettingsUnlocked = true
            return
        }
        pinChallenge = PINChallenge(
            purpose: .unlockSettings,
            acceptedProfileIDs: accepted,
            titleArabic: "أدخل الرقم السري لفتح الإعدادات",
            titleEnglish: "Enter PIN to open Settings")
    }

    /// Verify a PIN against the pending challenge; performs the
    /// gated action on success.
    @discardableResult
    func verifyPINChallenge(_ pin: String) -> Bool {
        guard let challenge = pinChallenge else { return false }
        guard ProfileSecurity.verify(
            pin: pin, anyOf: challenge.acceptedProfileIDs) else {
            return false
        }
        pinChallenge = nil
        switch challenge.purpose {
        case .switchProfile(let id):
            switchProfile(to: id)
        case .unlockSettings:
            kidsSettingsUnlocked = true
        }
        return true
    }

    /// Kids certification filter. Unknown certification stays visible
    /// (most add-on metas omit it); known over-limit titles hide.
    func kidsAllows(_ meta: MetaPreview) -> Bool {
        guard activeProfile.isKidsProfile else { return true }
        guard let rank = CertificationRank.rank(
            of: meta.certification) else { return true }
        return rank <= settings.kidsMaxCertification.rank
    }

    func kidsFiltered(_ items: [MetaPreview]) -> [MetaPreview] {
        items.filter { kidsAllows($0) }
    }

    func setKidsProfile(profileID: String, isKids: Bool) {
        guard let index = profiles.firstIndex(
            where: { $0.id == profileID }) else { return }
        var updated = profiles
        updated[index].isKidsProfile = isKids
        profiles = updated
    }

    func deleteProfile(id: String) {
        guard profiles.count > 1,
              profiles.contains(where: { $0.id == id }) else {
            return
        }
        ProfileSecurity.removePIN(profileID: id)
        UserDefaults.standard.removeObject(
            forKey: "wamda.trakt.lastSync." + id)
        let wasActive = activeProfileID == id
        profiles.removeAll { $0.id == id }
        if wasActive, let first = profiles.first {
            // switchProfile's same-id guard needs a stale
            // active id to differ from; it does (deleted id).
            switchProfile(to: first.id)
        }
        flushPersistence(forceRotation: true)
        publishTopShelf(force: true)
    }

    // MARK: Library & watched state (active profile)

    func isInLibrary(metaID: String) -> Bool {
        activeProfile.library.contains { $0.metaID == metaID }
    }

    func toggleLibrary(_ item: MediaCollection.Item) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            // Type is part of identity: tmdb:123 the movie and
            // tmdb:123 the series must not toggle each other.
            if let index = profile.library.firstIndex(where: {
                $0.metaID == item.metaID && $0.type == item.type
            }) {
                profile.library.remove(at: index)
            } else {
                profile.library.append(item)
            }
        }
    }

    func isWatched(videoID: String) -> Bool {
        activeProfile.watchedVideoIDs.contains(videoID)
    }

    func setWatched(videoID: String, watched: Bool,
                    metaID: String? = nil, type: String = "movie") {
        guard !isGuestMode else { return }
        let identity = TraktIdentity.parse(
            videoID: videoID, metaID: metaID, type: type)
        // Fold tt/tmdb alias spellings of the same episode/
        // movie into one watched entry.
        let aliases = identity?.allLocalVideoIDs ?? [videoID]
        let wasWatched = aliases.contains {
            activeProfile.watchedVideoIDs.contains($0)
        }
        updateActiveProfile { profile in
            if watched {
                profile.watchedVideoIDs.removeAll {
                    aliases.contains($0) && $0 != videoID
                }
                if !profile.watchedVideoIDs.contains(videoID) {
                    profile.watchedVideoIDs.append(videoID)
                }
                // Finished titles leave continue-watching.
                profile.continueItems.removeAll {
                    aliases.contains($0.videoID)
                }
                for alias in aliases {
                    profile.progress.removeValue(forKey: alias)
                    profile.progressUpdatedAt.removeValue(
                        forKey: alias)
                }
            } else {
                profile.watchedVideoIDs.removeAll {
                    aliases.contains($0)
                }
            }
        }
        // Push mark AND unmark once (not on every progress
        // tick). Unmarks previously never reached Trakt, so
        // the next pull resurrected them.
        if watched != wasWatched {
            trakt.pushWatched(identity: identity, watched: watched)
        }
        publishTopShelf()
    }

    func setProgress(videoID: String, fraction: Double,
                     metaID: String? = nil, type: String = "movie",
                     name: String? = nil, poster: String? = nil) {
        guard !isGuestMode, fraction.isFinite else { return }
        let clamped = min(max(fraction, 0), 1)
        let now = Date().timeIntervalSince1970
        let identity = TraktIdentity.parse(
            videoID: videoID, metaID: metaID, type: type)
        let aliases = identity?.allLocalVideoIDs ?? [videoID]
        updateActiveProfile { profile in
            if clamped <= 0 || clamped >= 0.95 {
                // Finished/reset: progress and the continue row
                // go together. The old code stored >=0.95
                // progress but left the stale continue item (and
                // its Top Shelf entry) behind forever.
                for alias in aliases {
                    profile.progress.removeValue(forKey: alias)
                    profile.progressUpdatedAt.removeValue(
                        forKey: alias)
                }
                profile.continueItems.removeAll {
                    aliases.contains($0.videoID)
                }
                return
            }
            for alias in aliases where alias != videoID {
                profile.progress.removeValue(forKey: alias)
                profile.progressUpdatedAt.removeValue(forKey: alias)
            }
            profile.progress[videoID] = clamped
            profile.progressUpdatedAt[videoID] = now
            let existing = profile.continueItems.first {
                aliases.contains($0.videoID)
            }
            let item = ContinueItem(
                videoID: videoID,
                metaID: metaID ?? existing?.metaID ?? videoID,
                type: type,
                name: name ?? existing?.name ?? videoID,
                poster: poster ?? existing?.poster,
                progress: clamped,
                updatedAt: now)
            profile.continueItems.removeAll {
                aliases.contains($0.videoID)
            }
            profile.continueItems.append(item)
            profile.continueItems.sort {
                $0.updatedAt > $1.updatedAt
            }
            if profile.continueItems.count > 100 {
                profile.continueItems = Array(
                    profile.continueItems.prefix(100))
            }
        }
        publishTopShelf()
    }

    // MARK: Watchlist (أبغى أشوفه, Trakt-synced)

    func isInWatchlist(metaID: String) -> Bool {
        activeProfile.watchlist.contains { $0.metaID == metaID }
    }

    /// قائمتي is unified: local library + Trakt watchlist are one list.
    func isInMyList(metaID: String) -> Bool {
        isInLibrary(metaID: metaID) || isInWatchlist(metaID: metaID)
    }

    func toggleMyList(_ item: MediaCollection.Item) {
        guard !isGuestMode else { return }
        let adding = !activeProfile.library.contains {
            $0.metaID == item.metaID && $0.type == item.type
        } && !activeProfile.watchlist.contains {
            $0.metaID == item.metaID && $0.type == item.type
        }
        var stamped = item
        if stamped.addedAt == nil {
            stamped.addedAt = Date().timeIntervalSince1970
        }
        updateActiveProfile { profile in
            if adding {
                if !profile.library.contains(where: {
                    $0.metaID == item.metaID && $0.type == item.type
                }) {
                    profile.library.append(stamped)
                }
                if !profile.watchlist.contains(where: {
                    $0.metaID == item.metaID && $0.type == item.type
                }) {
                    profile.watchlist.append(stamped)
                }
            } else {
                profile.library.removeAll {
                    $0.metaID == item.metaID && $0.type == item.type
                }
                profile.watchlist.removeAll {
                    $0.metaID == item.metaID && $0.type == item.type
                }
                profile.watchlistSyncedIDs.removeAll {
                    $0 == item.metaID
                }
            }
        }
        trakt.pushWatchlistChange(
            metaID: item.metaID, type: item.type, added: adding)
        // Poster flies to قائمتي on add; subtle fade on remove.
        // Source frame is whatever poster last reported for this
        // title (card long-press, detail header, home hero row
        // card); nil falls back to screen centre in the overlay.
        myListFlight = MyListFlightEvent(
            poster: item.poster, title: item.name,
            from: posterFrames[item.metaID], adding: adding)
    }

    /// Union of library + watchlist, deduped (قائمتي grid source).
    var myListItems: [MediaCollection.Item] {
        var seen = Set<String>()
        var result: [MediaCollection.Item] = []
        for item in activeProfile.watchlist + activeProfile.library
        where seen.insert(item.type + "|" + item.metaID).inserted {
            result.append(item)
        }
        return result
    }

    func toggleWatchlist(_ item: MediaCollection.Item) {
        guard !isGuestMode else { return }
        let adding = !activeProfile.watchlist.contains {
            $0.metaID == item.metaID && $0.type == item.type
        }
        updateActiveProfile { profile in
            if adding {
                profile.watchlist.append(item)
            } else {
                profile.watchlist.removeAll {
                    $0.metaID == item.metaID && $0.type == item.type
                }
                profile.watchlistSyncedIDs.removeAll {
                    $0 == item.metaID
                }
            }
        }
        trakt.pushWatchlistChange(
            metaID: item.metaID, type: item.type, added: adding)
    }

    /// Merge the Trakt watchlist into a SPECIFIC profile:
    /// remote removals (previously synced, now gone) drop
    /// locally; remote additions appear locally; returns local
    /// items Trakt has not seen (caller pushes them).
    /// `aliases` maps a remote metaID to its other spellings
    /// (tt… <-> tmdb:…) so a title already listed under the
    /// other spelling is folded, not duplicated.
    func applyTraktWatchlist(
        remote: [MediaCollection.Item],
        aliases: [String: [String]] = [:],
        profileID: String? = nil)
        -> [MediaCollection.Item] {
        var unsynced: [MediaCollection.Item] = []
        let targetID = profileID ?? activeProfileID
        updateProfile(id: targetID) { profile in
            // Remote identity set including alias spellings.
            var remoteKeys = Set<String>()
            for item in remote {
                remoteKeys.insert(item.type + "|" + item.metaID)
                for alias in aliases[item.metaID] ?? [] {
                    remoteKeys.insert(item.type + "|" + alias)
                }
            }
            let previouslySynced = Set(profile.watchlistSyncedIDs)
            profile.watchlist.removeAll { item in
                previouslySynced.contains(item.metaID)
                    && !remoteKeys.contains(
                        item.type + "|" + item.metaID)
            }
            for item in remote {
                let spellings = [item.metaID]
                    + (aliases[item.metaID] ?? [])
                if let index = profile.watchlist.firstIndex(
                    where: {
                        $0.type == item.type
                            && spellings.contains($0.metaID)
                    }) {
                    // Fold alias spelling to the remote one,
                    // keeping local poster/name richness.
                    if profile.watchlist[index].metaID
                        != item.metaID {
                        profile.watchlist[index].metaID = item.metaID
                    }
                } else {
                    profile.watchlist.append(item)
                }
                // The library half of قائمتي folds too.
                for index in profile.library.indices
                where profile.library[index].type == item.type
                    && spellings.contains(
                        profile.library[index].metaID)
                    && profile.library[index].metaID != item.metaID {
                    profile.library[index].metaID = item.metaID
                }
            }
            profile.watchlistSyncedIDs = Array(
                Set(remote.map { $0.metaID }))
            unsynced = profile.watchlist.filter {
                !remoteKeys.contains($0.type + "|" + $0.metaID)
            }
            profile.watchlist = Self.cappedItems(
                profile.watchlist, limit: 1000)
        }
        return unsynced
    }

    func markWatchlistSynced(metaID: String, synced: Bool,
                             profileID: String? = nil) {
        updateProfile(id: profileID ?? activeProfileID) { profile in
            if synced {
                if !profile.watchlistSyncedIDs.contains(metaID) {
                    profile.watchlistSyncedIDs.append(metaID)
                }
            } else {
                profile.watchlistSyncedIDs.removeAll {
                    $0 == metaID
                }
            }
        }
    }

    // MARK: Personal star rating (تقييمي, Trakt-synced)

    func personalRating(metaID: String) -> Int? {
        activeProfile.personalRatings[metaID]
    }

    /// Type-qualified rating key. tmdb:123 the movie and
    /// tmdb:123 the series are different titles; the legacy
    /// bare-metaID key is kept in sync for existing readers.
    private static func ratingKey(metaID: String,
                                  type: String) -> String {
        type + "|" + metaID
    }

    /// Set/clear the personal 1...5 star rating; pushes to Trakt
    /// immediately (rating = stars x 2 on Trakt's 1...10 scale).
    func setPersonalRating(metaID: String, type: String, stars: Int?) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            let key = Self.ratingKey(metaID: metaID, type: type)
            if let stars {
                let value = min(max(stars, 1), 5)
                profile.personalRatings[key] = value
                profile.personalRatings[metaID] = value
            } else {
                profile.personalRatings.removeValue(forKey: key)
                // Legacy key survives only if the other type
                // with the same tmdb id still has a rating.
                let otherType = type == "series" ? "movie" : "series"
                if let other = profile.personalRatings[
                    Self.ratingKey(metaID: metaID, type: otherType)] {
                    profile.personalRatings[metaID] = other
                } else {
                    profile.personalRatings.removeValue(
                        forKey: metaID)
                }
            }
        }
        trakt.pushPersonalRating(metaID: metaID, type: type,
                                 stars: stars,
                                 profileID: activeProfileID)
    }

    /// Set/clear the like/dislike verdict. Persists to
    /// `Profile.verdicts` (and mirrors the legacy star value so
    /// older builds/pulls stay consistent), then pushes to Trakt
    /// through the existing rating path: like = 5 stars = Trakt
    /// 10, dislike = 1 star = Trakt 2, clear deletes the rating.
    func setVerdict(metaID: String, type: String,
                    verdict: PersonalVerdict?) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            let key = Self.ratingKey(metaID: metaID, type: type)
            if let verdict {
                profile.verdicts[key] = verdict
                profile.verdicts[metaID] = verdict
                profile.personalRatings[key] =
                    verdict.starsEquivalent
                profile.personalRatings[metaID] =
                    verdict.starsEquivalent
            } else {
                profile.verdicts.removeValue(forKey: key)
                profile.personalRatings.removeValue(forKey: key)
                let otherType = type == "series" ? "movie" : "series"
                let otherKey = Self.ratingKey(
                    metaID: metaID, type: otherType)
                if let other = profile.verdicts[otherKey] {
                    profile.verdicts[metaID] = other
                    profile.personalRatings[metaID] =
                        other.starsEquivalent
                } else {
                    profile.verdicts.removeValue(forKey: metaID)
                    profile.personalRatings.removeValue(
                        forKey: metaID)
                }
            }
        }
        trakt.pushPersonalRating(
            metaID: metaID, type: type,
            stars: verdict?.starsEquivalent,
            profileID: activeProfileID)
    }

    /// Merge ratings pulled from Trakt into a specific
    /// profile (remote wins for titles it knows; local-only
    /// ratings are returned for the caller to push up).
    /// Entries carry their type and alias spellings so a
    /// tmdb-rated movie never overwrites the same-numbered
    /// series, and a tt… remote rating folds a local tmdb:…
    /// one instead of duplicating it.
    func applyTraktRatings(
        remote: [(metaID: String, type: String, stars: Int,
                  aliases: [String])],
        profileID: String? = nil) -> [String: Int] {
        var localOnly: [String: Int] = [:]
        updateProfile(id: profileID ?? activeProfileID) { profile in
            var remoteKeys = Set<String>()
            for entry in remote {
                let spellings = [entry.metaID] + entry.aliases
                for spelling in spellings {
                    remoteKeys.insert(Self.ratingKey(
                        metaID: spelling, type: entry.type))
                    remoteKeys.insert(spelling)
                }
                // Clear alias spellings, then write canonical.
                for spelling in entry.aliases {
                    profile.personalRatings.removeValue(
                        forKey: Self.ratingKey(
                            metaID: spelling, type: entry.type))
                    profile.verdicts.removeValue(
                        forKey: Self.ratingKey(
                            metaID: spelling, type: entry.type))
                }
                let key = Self.ratingKey(
                    metaID: entry.metaID, type: entry.type)
                profile.personalRatings[key] = entry.stars
                profile.personalRatings[entry.metaID] = entry.stars
                if let verdict = PersonalVerdict(
                    stars: entry.stars) {
                    profile.verdicts[key] = verdict
                    profile.verdicts[entry.metaID] = verdict
                } else {
                    profile.verdicts.removeValue(forKey: key)
                    profile.verdicts.removeValue(
                        forKey: entry.metaID)
                }
            }
            // Local-only: typed keys Trakt does not know.
            // (Legacy bare keys duplicate typed ones and are
            // not pushed separately.)
            for (key, stars) in profile.personalRatings
            where key.contains("|")
                && !remoteKeys.contains(key) {
                let metaID = String(key.drop(
                    while: { $0 != "|" }).dropFirst())
                if localOnly[metaID] == nil {
                    localOnly[metaID] = stars
                }
            }
            // Legacy-only ratings (pre-typed-key saves) still
            // count as local-only so they get pushed once.
            for (key, stars) in profile.personalRatings
            where !key.contains("|")
                && !remoteKeys.contains(key)
                && profile.personalRatings[
                    Self.ratingKey(metaID: key, type: "movie")]
                    == nil
                && profile.personalRatings[
                    Self.ratingKey(metaID: key, type: "series")]
                    == nil {
                if localOnly[key] == nil {
                    localOnly[key] = stars
                }
            }
        }
        return localOnly
    }

    // MARK: Per-title offsets & viewing history

    func subtitleOffsetMs(videoID: String) -> Int {
        activeProfile.subtitleOffsetsMs[videoID]
            ?? settings.subtitleOffsetMs
    }

    func audioOffsetMs(videoID: String) -> Int {
        activeProfile.audioOffsetsMs[videoID] ?? settings.audioOffsetMs
    }

    func setOffsets(videoID: String, subtitleMs: Int, audioMs: Int) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            profile.subtitleOffsetsMs[videoID] =
                min(max(subtitleMs, -60_000), 60_000)
            profile.audioOffsetsMs[videoID] =
                min(max(audioMs, -60_000), 60_000)
        }
    }

    /// Record a finished internal-playback session for statistics.
    func recordWatchSession(videoID: String, metaID: String?,
                            type: String, name: String,
                            genres: [String], seconds: Double,
                            completed: Bool) {
        guard !isGuestMode, seconds.isFinite,
              seconds >= 20 || completed else { return }
        updateActiveProfile { profile in
            profile.watchHistory.append(WatchEvent(
                videoID: videoID, metaID: metaID ?? videoID,
                type: type,
                name: String(name.prefix(200)),
                genres: Array(genres.prefix(8)),
                seconds: min(max(seconds, 0), 86_400),
                completed: completed))
            // Cap history so persistence stays light.
            if profile.watchHistory.count > 500 {
                profile.watchHistory.removeFirst(
                    profile.watchHistory.count - 500)
            }
        }
    }

    // MARK: Trakt pull merge (newest wins)

    /// Merges Trakt /sync/playback + /sync/watched/* payloads
    /// into a SPECIFIC profile (the one that started the
    /// pull). Playback progress applies only when Trakt's
    /// paused_at is newer than the local write; watched marks
    /// clear stale progress; tt/tmdb alias spellings fold into
    /// one entry. Set/dictionary based throughout: the old
    /// per-entry `contains` scans over watched/continue arrays
    /// were O(n^2) on a large Trakt history and froze the UI
    /// on the main actor.
    func applyTraktPull(playback: [[String: Any]],
                        watchedMovies: [[String: Any]],
                        watchedShows: [[String: Any]],
                        profileID: String? = nil) {
        updateProfile(id: profileID ?? activeProfileID) { profile in
            var watchedSet = Set(profile.watchedVideoIDs)
            var continueByVideoID: [String: ContinueItem] = [:]
            for item in profile.continueItems {
                continueByVideoID[item.videoID] = item
            }

            for entry in playback.prefix(500) {
                guard let parsed = Self.parseTraktPlayback(entry)
                else { continue }
                let identity = parsed.identity
                let videoID = identity.localVideoID
                let aliases = identity.allLocalVideoIDs
                let localAt = aliases.compactMap {
                    profile.progressUpdatedAt[$0]
                }.max() ?? 0
                guard parsed.pausedAt >= localAt,
                      parsed.fraction > 0,
                      parsed.fraction < 0.95 else { continue }
                for alias in aliases where alias != videoID {
                    profile.progress.removeValue(forKey: alias)
                    profile.progressUpdatedAt.removeValue(
                        forKey: alias)
                    continueByVideoID.removeValue(forKey: alias)
                }
                profile.progress[videoID] = parsed.fraction
                profile.progressUpdatedAt[videoID] = parsed.pausedAt
                let poster = aliases.compactMap {
                    continueByVideoID[$0]?.poster
                }.first
                continueByVideoID[videoID] = ContinueItem(
                    videoID: videoID,
                    metaID: identity.localMetaID,
                    type: identity.kind == .episode
                        ? "series" : "movie",
                    name: parsed.name,
                    poster: poster,
                    progress: parsed.fraction,
                    updatedAt: parsed.pausedAt)
            }

            func applyWatched(_ identity: TraktIdentity,
                              at: Double?) {
                let videoID = identity.localVideoID
                let aliases = identity.allLocalVideoIDs
                for alias in aliases where alias != videoID {
                    watchedSet.remove(alias)
                }
                watchedSet.insert(videoID)
                // Clear progress only when the watch is at
                // least as new as the saved position (a rewatch
                // in progress stays in the row).
                let progressAt = aliases.compactMap {
                    profile.progressUpdatedAt[$0]
                }.max() ?? 0
                if (at ?? .infinity) >= progressAt {
                    for alias in aliases {
                        profile.progress.removeValue(forKey: alias)
                        profile.progressUpdatedAt.removeValue(
                            forKey: alias)
                        continueByVideoID.removeValue(forKey: alias)
                    }
                }
            }

            for entry in watchedMovies {
                guard let movie = entry["movie"] as? [String: Any],
                      let identity = Self.identity(from: movie)
                else { continue }
                applyWatched(
                    identity,
                    at: Self.epoch(entry["last_watched_at"]))
            }
            for entry in watchedShows {
                guard let show = entry["show"] as? [String: Any],
                      let showIdentity = Self.identity(from: show)
                else { continue }
                for season in entry["seasons"]
                    as? [[String: Any]] ?? [] {
                    guard let seasonNumber =
                        (season["number"] as? NSNumber)?.intValue
                    else { continue }
                    for episode in season["episodes"]
                        as? [[String: Any]] ?? [] {
                        guard let episodeNumber =
                            (episode["number"] as? NSNumber)?
                                .intValue,
                              let identity = TraktIdentity
                                .fromTraktIDs(
                                    imdb: showIdentity.imdb,
                                    tmdb: showIdentity.tmdb,
                                    season: seasonNumber,
                                    episode: episodeNumber)
                        else { continue }
                        applyWatched(
                            identity,
                            at: Self.epoch(
                                episode["last_watched_at"])
                                ?? Self.epoch(
                                    entry["last_watched_at"]))
                    }
                }
            }

            // Preserve local append order for existing entries,
            // then append newly learned ones; cap the tail
            // (newest) so a huge Trakt history cannot blow the
            // persistence budget.
            var orderedWatched = profile.watchedVideoIDs.filter {
                watchedSet.contains($0)
            }
            let existing = Set(orderedWatched)
            orderedWatched += watchedSet.subtracting(existing)
                .sorted()
            profile.watchedVideoIDs = Array(
                orderedWatched.suffix(20_000))
            profile.continueItems = Array(
                continueByVideoID.values
                    .sorted { $0.updatedAt > $1.updatedAt }
                    .prefix(100))
            Self.pruneProgress(of: &profile)
        }
        if (profileID ?? activeProfileID) == activeProfileID {
            publishTopShelf()
        }
    }

    private static func identity(from object: [String: Any],
                                 season: Int? = nil,
                                 episode: Int? = nil) -> TraktIdentity? {
        let ids = object["ids"] as? [String: Any] ?? [:]
        return TraktIdentity.fromTraktIDs(
            imdb: ids["imdb"] as? String,
            tmdb: (ids["tmdb"] as? NSNumber)?.intValue,
            season: season, episode: episode)
    }

    private static func parseTraktPlayback(_ entry: [String: Any])
        -> (identity: TraktIdentity, fraction: Double,
            pausedAt: Double, name: String)? {
        let percent = (entry["progress"] as? NSNumber)?.doubleValue ?? 0
        let pausedAt = epoch(entry["paused_at"]) ?? 0
        if let movie = entry["movie"] as? [String: Any],
           let identity = identity(from: movie) {
            return (identity, min(max(percent / 100, 0), 1), pausedAt,
                    movie["title"] as? String ?? identity.localVideoID)
        }
        if let show = entry["show"] as? [String: Any],
           let episode = entry["episode"] as? [String: Any],
           let season = (episode["season"] as? NSNumber)?.intValue,
           let number = (episode["number"] as? NSNumber)?.intValue,
           let identity = identity(from: show, season: season,
                                   episode: number) {
            let showTitle = show["title"] as? String
                ?? identity.localMetaID
            return (identity, min(max(percent / 100, 0), 1), pausedAt,
                    "\(showTitle) S\(season) E\(number)")
        }
        return nil
    }

    // Shared formatters: allocating an ISO8601DateFormatter
    // per history entry was a measurable part of the pull
    // freeze. Main-actor use only (AppStore is @MainActor).
    private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime,
                                   .withFractionalSeconds]
        return formatter
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func epoch(_ value: Any?) -> Double? {
        guard let text = value as? String else { return nil }
        if let date = isoFractional.date(from: text) {
            return date.timeIntervalSince1970
        }
        return isoPlain.date(from: text)?.timeIntervalSince1970
    }

    private func updateActiveProfile(
        _ mutate: (inout Profile) -> Void) {
        updateProfile(id: activeProfileID, mutate)
    }

    /// Mutate a specific profile by id. No-op when the profile
    /// was deleted mid-operation (async Trakt merges).
    @discardableResult
    private func updateProfile(
        id: String, _ mutate: (inout Profile) -> Void) -> Bool {
        guard let index = profiles.firstIndex(
            where: { $0.id == id }) else { return false }
        var updated = profiles
        mutate(&updated[index])
        guard updated != profiles else { return true }
        profiles = updated
        if id == activeProfileID {
            // Keep the settings mirror in sync when a targeted
            // mutation touched the active profile's settings.
            let mirrored = updated[index].settings
            if mirrored != settings {
                isSwitchingProfile = true
                settings = mirrored
                isSwitchingProfile = false
            }
        }
        return true
    }

    // MARK: Add-ons

    /// Import an add-on by manifest URL. This is the working path until
    /// Stremio/Nuvio account sync is verified and implemented.
    func importAddon(manifestURL rawURL: String) async throws {
        let url = Self.normalizedManifestURL(rawURL)
        let manifest = try await addonClient.fetchManifest(
            manifestURL: url)
        // AppStore is @MainActor, so this async method already
        // resumes on the main actor after the await above.
        if let index = addons.firstIndex(where: {
            $0.manifestURL == url
        }) {
            // Re-import refreshes the manifest but keeps the
            // user's enabled flag (it used to silently
            // re-enable a disabled add-on).
            addons[index].manifest = manifest
            ensureCatalogRows(for: addons[index])
        } else {
            guard addons.count < 100 else {
                throw AccountError.server(
                    "وصلت حد الإضافات (100) — احذف إضافة قبل إضافة جديدة.")
            }
            let addon = InstalledAddon(
                manifestURL: url, manifest: manifest)
            addons.append(addon)
            ensureCatalogRows(for: addon)
        }
        // Structural: write through immediately. The coalesced
        // persist left a window where installing an update
        // right after adding an add-on lost the add-on.
        flushPersistence(forceRotation: true)
    }

    /// Accept the shapes users actually paste: `stremio://…`
    /// install links, a bare host/path with no scheme, a
    /// trailing slash, or the add-on's configure page URL
    /// (`…/configure` -> `…/manifest.json`). Query strings
    /// (baked config) are preserved.
    static func normalizedManifestURL(_ raw: String) -> String {
        var url = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if url.lowercased().hasPrefix("stremio://") {
            url = "https://" + String(url.dropFirst(
                "stremio://".count))
        }
        if !url.contains("://") {
            url = "https://" + url
        }
        // Split query so path surgery never eats the config.
        var query = ""
        if let queryStart = url.firstIndex(of: "?") {
            query = String(url[queryStart...])
            url = String(url[..<queryStart])
        }
        while url.hasSuffix("/") { url.removeLast() }
        if url.hasSuffix("/configure") {
            url = String(url.dropLast("/configure".count))
                + "/manifest.json"
        } else if !url.hasSuffix("/manifest.json") {
            url += "/manifest.json"
        }
        return url + query
    }

    func removeAddon(manifestURL: String) {
        addons.removeAll { $0.manifestURL == manifestURL }
        homeCatalogItems.removeAll {
            $0.sourceManifestURL == manifestURL
        }
        // Rows go from EVERY profile, not just the active one —
        // dead rows in other profiles rendered as empty/missing
        // Home sections (item 18).
        mutateAllProfiles { profile in
            profile.settings.homeRows.removeAll {
                $0.addonManifestURL == manifestURL
            }
        }
        flushPersistence(forceRotation: true)
    }

    func setAddonEnabled(manifestURL: String, enabled: Bool) {
        guard let index = addons.firstIndex(where: { $0.manifestURL == manifestURL }) else { return }
        addons[index].isEnabled = enabled
        if enabled { refreshCatalogRows() }
        flushPersistence(forceRotation: true)
    }

    /// Home rows for every enabled add-on catalog, in EVERY
    /// profile (item 18). Called on launch, add-on import/enable,
    /// and profile switch. Existing rows (order, hidden state) are
    /// preserved; only missing rows are appended. Catalogs that
    /// require an extra cannot load bare and are skipped.
    func refreshCatalogRows() {
        mutateAllProfiles { profile in
            // Mutable + de-duplicated: duplicate catalog entries
            // in one manifest used to append duplicate row IDs
            // (duplicate ForEach IDs = vanishing Home rows).
            var configured = Set<String>()
            let installedURLs = Set(
                addons.map { $0.manifestURL })
            profile.settings.homeRows =
                profile.settings.homeRows.filter { row in
                    // Dead rows for removed add-ons
                    // rendered as permanently empty Home
                    // sections; only built-in/collection rows
                    // and installed add-on rows survive.
                    if let url = row.addonManifestURL,
                       !installedURLs.contains(url) {
                        return false
                    }
                    return configured.insert(row.id).inserted
                }
            for addon in enabledAddons {
                for catalog in addon.manifest.catalogs ?? [] {
                    let requiresExtra = catalog.extra?.contains {
                        $0.isRequired == true
                    } ?? false
                    if requiresExtra { continue }
                    let rowID = "catalog|\(addon.manifestURL)"
                        + "|\(catalog.type)|\(catalog.id)"
                    guard configured.insert(rowID).inserted else {
                        continue
                    }
                    profile.settings.homeRows.append(HomeRowConfig(
                        id: rowID,
                        kind: .catalog,
                        title: catalog.name ?? addon.manifest.name,
                        addonManifestURL: addon.manifestURL,
                        catalogType: catalog.type,
                        catalogID: catalog.id))
                }
            }
        }
    }

    /// Apply a mutation to all profiles and re-mirror the active
    /// profile's settings. No-op publish when nothing changed.
    private func mutateAllProfiles(
        _ mutate: (inout Profile) -> Void) {
        var updated = profiles
        for index in updated.indices { mutate(&updated[index]) }
        guard updated != profiles else { return }
        profiles = updated
        isSwitchingProfile = true
        settings = activeProfile.settings
        isSwitchingProfile = false
    }

    /// New add-ons get home rows for their catalogs (user can reorder/hide).
    private func ensureCatalogRows(for addon: InstalledAddon) {
        // Re-import with a changed manifest: drop this add-on's
        // rows for catalogs that no longer exist (they rendered as
        // permanently empty rows), then add any new ones.
        let liveRowIDs = Set((addon.manifest.catalogs ?? []).map {
            "catalog|\(addon.manifestURL)|\($0.type)|\($0.id)"
        })
        mutateAllProfiles { profile in
            profile.settings.homeRows.removeAll {
                $0.addonManifestURL == addon.manifestURL
                    && !liveRowIDs.contains($0.id)
            }
        }
        refreshCatalogRows()
    }

    // MARK: Data pruning & sanitizing

    /// Dedupe (type+metaID, first wins) and cap a media list.
    static func cappedItems(_ items: [MediaCollection.Item],
                            limit: Int)
        -> [MediaCollection.Item] {
        var seen = Set<String>()
        var result: [MediaCollection.Item] = []
        for var item in items {
            item.metaID = item.metaID.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !item.metaID.isEmpty,
                  seen.insert(item.type + "|" + item.metaID)
                      .inserted else { continue }
            item.name = String(item.name.prefix(300))
            if let overview = item.overview {
                item.overview = String(overview.prefix(2_000))
            }
            if let genres = item.genres {
                item.genres = Array(genres.prefix(12))
            }
            result.append(item)
            if result.count >= limit { break }
        }
        return result
    }

    /// Progress dicts keep only plausible, recent entries:
    /// finished/zero fractions, entries with no timestamp, and
    /// anything untouched for 180 days are dropped; the rest
    /// are capped newest-first. Unbounded progress was a main
    /// driver of persistence-budget blowouts.
    static func pruneProgress(of profile: inout Profile) {
        let now = Date().timeIntervalSince1970
        let cutoff = now - 180 * 24 * 60 * 60
        var kept: [(String, Double, Double)] = []
        for (videoID, fraction) in profile.progress {
            let at = profile.progressUpdatedAt[videoID] ?? 0
            guard fraction.isFinite, fraction > 0,
                  fraction < 0.95, at >= cutoff,
                  at <= now + 24 * 60 * 60 else { continue }
            kept.append((videoID, fraction, at))
        }
        kept.sort { $0.2 > $1.2 }
        let capped = kept.prefix(500)
        profile.progress = Dictionary(
            uniqueKeysWithValues: capped.map { ($0.0, $0.1) })
        profile.progressUpdatedAt = Dictionary(
            uniqueKeysWithValues: capped.map { ($0.0, $0.2) })
    }

    /// Full per-profile prune/dedupe, applied on load and to
    /// the persistence snapshot. Caps are generous for real
    /// use and only bite on runaway/corrupt accumulation.
    static func prunedProfile(_ input: Profile) -> Profile {
        // Fast path: flushPersistence prunes a snapshot on
        // every coalesced progress write, so a profile already
        // within caps must not pay full dedupe/sort costs on
        // the main actor each time (load/merge paths dedupe).
        if input.library.count <= 1000,
           input.watchlist.count <= 1000,
           input.collections.count <= 50,
           input.watchedVideoIDs.count <= 20_000,
           input.continueItems.count <= 100,
           input.watchHistory.count <= 500,
           input.progress.count <= 500,
           input.personalRatings.count <= 5000,
           input.verdicts.count <= 5000,
           input.serverMemory.count <= 500,
           input.subtitleOffsetsMs.count <= 500,
           input.audioOffsetsMs.count <= 500,
           input.skipMarks.count <= 500 {
            var profile = input
            profile.settings = sanitizedSettings(input.settings)
            pruneProgress(of: &profile)
            profile.continueItems = profile.continueItems
                .filter { $0.progress > 0 && $0.progress < 0.95 }
            return profile
        }
        var profile = input
        profile.name = String(profile.name.prefix(40))
        profile.settings = sanitizedSettings(profile.settings)
        profile.library = cappedItems(profile.library,
                                      limit: 1000)
        profile.watchlist = cappedItems(profile.watchlist,
                                        limit: 1000)
        profile.watchlistSyncedIDs = Array(
            Set(profile.watchlistSyncedIDs).prefix(1000))
        profile.collections = Array(profile.collections
            .prefix(50)).map { collection in
                var collection = collection
                collection.name = String(
                    collection.name.prefix(80))
                collection.items = cappedItems(
                    collection.items, limit: 500)
                return collection
            }
        var seenWatched = Set<String>()
        profile.watchedVideoIDs = Array(profile.watchedVideoIDs
            .filter { seenWatched.insert($0).inserted }
            .suffix(20_000))
        pruneProgress(of: &profile)
        var seenContinue = Set<String>()
        profile.continueItems = Array(profile.continueItems
            .filter {
                $0.progress > 0 && $0.progress < 0.95
                    && seenContinue.insert($0.videoID).inserted
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(100))
        if profile.watchHistory.count > 500 {
            profile.watchHistory = Array(
                profile.watchHistory.suffix(500))
        }
        profile.personalRatings = Dictionary(
            uniqueKeysWithValues: profile.personalRatings
                .filter { (1...5).contains($0.value) }
                .prefix(5000).map { ($0.key, $0.value) })
        if profile.verdicts.count > 5000 {
            profile.verdicts = Dictionary(
                uniqueKeysWithValues: profile.verdicts
                    .prefix(5000).map { ($0.key, $0.value) })
        }
        if profile.serverMemory.count > 500 {
            let newest = profile.serverMemory
                .sorted { $0.value.updatedAt > $1.value.updatedAt }
                .prefix(500)
            profile.serverMemory = Dictionary(
                uniqueKeysWithValues: newest.map {
                    ($0.key, $0.value)
                })
        }
        if profile.subtitleOffsetsMs.count > 500 {
            profile.subtitleOffsetsMs = Dictionary(
                uniqueKeysWithValues: profile.subtitleOffsetsMs
                    .prefix(500).map { ($0.key, $0.value) })
        }
        if profile.audioOffsetsMs.count > 500 {
            profile.audioOffsetsMs = Dictionary(
                uniqueKeysWithValues: profile.audioOffsetsMs
                    .prefix(500).map { ($0.key, $0.value) })
        }
        if profile.skipMarks.count > 500 {
            profile.skipMarks = Dictionary(
                uniqueKeysWithValues: profile.skipMarks
                    .prefix(500).map { ($0.key, $0.value) })
        }
        return profile
    }

    /// Clamp numeric settings into their valid ranges. Import
    /// (and a corrupt save) could otherwise persist values the
    /// UI never produces — 100000% text, negative buffers,
    /// hour 99 — and every consumer had to defend itself.
    static func sanitizedSettings(
        _ input: CustomizationSettings) -> CustomizationSettings {
        var settings = input
        settings.textSizePercent = min(
            max(settings.textSizePercent, 50), 200)
        settings.subtitleSizePercent = min(
            max(settings.subtitleSizePercent, 50), 250)
        settings.oledBlackIntensity = settings
            .oledBlackIntensity.isFinite
            ? min(max(settings.oledBlackIntensity, 0), 1) : 1
        settings.maxStreamSizeGB = settings.maxStreamSizeGB
            .isFinite
            ? min(max(settings.maxStreamSizeGB, 0), 500) : 0
        settings.subtitleOffsetMs = min(
            max(settings.subtitleOffsetMs, -60_000), 60_000)
        settings.audioOffsetMs = min(
            max(settings.audioOffsetMs, -60_000), 60_000)
        settings.defaultPlaybackSpeed = settings
            .defaultPlaybackSpeed.isFinite
            ? min(max(settings.defaultPlaybackSpeed, 0.25), 3)
            : 1
        settings.screensaverMinutes = min(
            max(settings.screensaverMinutes, 0), 240)
        settings.dayThemeStartHour = min(
            max(settings.dayThemeStartHour, 0), 23)
        settings.eveningThemeStartHour = min(
            max(settings.eveningThemeStartHour, 0), 23)
        settings.autoMinQualityRank = min(
            max(settings.autoMinQualityRank, 0), 4)
        settings.autoMaxQualityRank = min(
            max(settings.autoMaxQualityRank,
                settings.autoMinQualityRank), 4)
        // Home rows: dedupe ids, cap, drop rows with no target.
        var seenRows = Set<String>()
        settings.homeRows = Array(settings.homeRows.filter {
            seenRows.insert($0.id).inserted
        }.prefix(200))
        return settings
    }

    // MARK: Settings import / export

    /// Strip credentials from a URL for export: add-on manifest
    /// URLs carry baked config in the query (API keys, debrid
    /// tokens), and homeRows embed those URLs verbatim — the
    /// old export leaked them into a shareable JSON file.
    private static func redactedURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var url = raw
        if let fragment = url.firstIndex(of: "#") {
            url = String(url[..<fragment])
        }
        if let query = url.firstIndex(of: "?") {
            url = String(url[..<query])
        }
        // user:password@host credentials, if any.
        if let schemeEnd = url.range(of: "://"),
           let at = url[schemeEnd.upperBound...]
               .firstIndex(of: "@") {
            url = String(url[..<schemeEnd.upperBound])
                + String(url[url.index(after: at)...])
        }
        return url
    }

    /// Export active profile settings as pretty JSON. No
    /// secrets: Keychain values are never in settings, and
    /// home-row add-on URLs are redacted (query/fragment and
    /// embedded credentials removed) because manifest URLs
    /// carry baked API keys. Catalog rows therefore re-resolve
    /// against installed add-ons on import.
    func exportSettingsJSON() -> String {
        var exported = Self.sanitizedSettings(settings)
        exported.homeRows = exported.homeRows.map { row in
            var row = row
            row.addonManifestURL = Self.redactedURL(
                row.addonManifestURL)
            // Row ids embed the full manifest URL too.
            if let url = row.addonManifestURL,
               row.id.contains("?") || row.id.contains("#") {
                let parts = row.id.split(
                    separator: "|", omittingEmptySubsequences: false)
                if parts.count >= 4 {
                    row.id = ([String(parts[0]), url]
                        + parts.dropFirst(2).map(String.init))
                        .joined(separator: "|")
                }
            }
            return row
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(exported),
              let text = String(data: data, encoding: .utf8)
        else { return "{}" }
        return text
    }

    enum SettingsImportError: LocalizedError {
        case empty
        case notSettings
        case tooLarge
        var errorDescription: String? {
            switch self {
            case .empty:
                return "الملف فارغ — ما تم استيراد شيء وإعداداتك مثل ما هي."
            case .notSettings:
                return "هذا الملف ما يحتوي إعدادات Wamda صالحة — ما تم تغيير شيء."
            case .tooLarge:
                return "ملف الاستيراد كبير بشكل غير معتاد — ما تم تغيير شيء."
            }
        }
    }

    /// Import settings JSON as a PARTIAL overlay on the
    /// current settings: only keys present in the payload
    /// change. The old code decoded the payload standalone, so
    /// importing a file with three keys reset every other
    /// setting to factory defaults. Empty/invalid/non-settings
    /// payloads are rejected WITHOUT touching current settings;
    /// wrong-typed values are skipped key-by-key instead of
    /// falling back to defaults; numeric values are clamped;
    /// catalog rows for add-ons that are not installed (or
    /// whose exported URL was redacted) are dropped and
    /// re-synthesized for installed add-ons.
    func importSettingsJSON(_ text: String) throws {
        let trimmed = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "{}", trimmed != "[]"
        else { throw SettingsImportError.empty }
        guard trimmed.utf8.count <= 1_000_000 else {
            throw SettingsImportError.tooLarge
        }
        guard var object = try? JSONSerialization.jsonObject(
                with: Data(trimmed.utf8)) as? [String: Any],
              !object.isEmpty else {
            throw SettingsImportError.notSettings
        }
        // Tolerate a wrapped export ({"settings": {...}}).
        if let wrapped = object["settings"] as? [String: Any],
           object.count <= 3 {
            object = wrapped
        }
        // Must look like Wamda settings, not any JSON object:
        // at least two recognised keys, or one plus homeRows.
        let knownKeys: Set<String> = [
            "language", "theme", "accentHex", "navigationStyle",
            "homeRows", "fontChoice", "textSizePercent",
            "settingsSchemaVersion", "posterShape",
            "playerPreference", "debridProvider",
            "traktSyncEnabled", "subtitleSizePercent",
            "preferredQuality", "bufferSize", "screensaverMinutes",
            // Optionals absent from the current encoding when nil.
            "backgroundHex"
        ]
        let recognised = knownKeys.intersection(object.keys)
        guard recognised.count >= 2
                || recognised.contains("homeRows") else {
            throw SettingsImportError.notSettings
        }
        // Overlay onto the CURRENT settings encoding, so absent
        // keys keep their current values. A value whose JSON
        // type disagrees with the current value's type is
        // skipped (the tolerant decoder would otherwise reset
        // that field to its factory default). Null is allowed
        // only where the current encoding has no key or an
        // explicit null (optionals).
        guard let currentData = try? JSONEncoder().encode(settings),
              var merged = (try? JSONSerialization.jsonObject(
                with: currentData)) as? [String: Any] else {
            throw SettingsImportError.notSettings
        }
        func jsonKind(_ value: Any) -> String {
            switch value {
            case is NSNull: return "null"
            case is NSNumber:
                // Bool bridges to NSNumber; distinguish via
                // the Objective-C type encoding.
                let number = value as! NSNumber
                return String(cString: number.objCType) == "c"
                    ? "bool" : "number"
            case is String: return "string"
            case is [Any]: return "array"
            case is [String: Any]: return "object"
            default: return "other"
            }
        }
        var appliedKeys = 0
        for (key, value) in object {
            guard merged[key] != nil
                    || knownKeys.contains(key) else { continue }
            if let current = merged[key] {
                let currentKind = jsonKind(current)
                let newKind = jsonKind(value)
                if newKind == "null" {
                    // Clearing an optional is legitimate only
                    // for hex colour fields; elsewhere keep
                    // the current value.
                    guard key == "accentHex"
                            || key == "backgroundHex" else {
                        continue
                    }
                } else if currentKind != newKind {
                    continue
                }
            }
            merged[key] = value
            appliedKeys += 1
        }
        guard appliedKeys > 0,
              let mergedData = try? JSONSerialization.data(
                withJSONObject: merged) else {
            throw SettingsImportError.notSettings
        }
        var decoded = try JSONDecoder().decode(
            CustomizationSettings.self, from: mergedData)
        decoded = Self.sanitizedSettings(decoded)
        // Catalog rows: keep only rows matching an installed
        // add-on (exact URL, or the redacted form of one);
        // refreshCatalogRows re-adds missing installed rows.
        let installedURLs = Set(addons.map { $0.manifestURL })
        let redactedInstalled = Set(addons.compactMap {
            Self.redactedURL($0.manifestURL)
        })
        decoded.homeRows = decoded.homeRows.filter { row in
            guard let url = row.addonManifestURL else {
                return true
            }
            return installedURLs.contains(url)
                || redactedInstalled.contains(url)
        }
        // Rewrite redacted row URLs/ids back to the installed
        // add-on's real manifest URL so the row can load.
        decoded.homeRows = decoded.homeRows.map { row in
            var row = row
            guard let url = row.addonManifestURL,
                  !installedURLs.contains(url),
                  let match = addons.first(where: {
                      Self.redactedURL($0.manifestURL) == url
                  }) else { return row }
            row.addonManifestURL = match.manifestURL
            if let catalogType = row.catalogType,
               let catalogID = row.catalogID {
                row.id = "catalog|\(match.manifestURL)"
                    + "|\(catalogType)|\(catalogID)"
            }
            return row
        }
        settings = decoded
        cinemaModeActive = settings.cinemaModeEnabled
        refreshCatalogRows()
        flushPersistence(forceRotation: true)
        publishTopShelf(force: true)
    }

    /// Export file locations, in preference order. tvOS has no
    /// user-visible Documents and it may not even be writable
    /// (the old Documents-only export silently failed there);
    /// Caches + the App Group container are the writable
    /// stores, with Documents kept as a best-effort mirror for
    /// builds where it exists.
    private static func settingsFileURLs() -> [URL] {
        var urls = fileURLs("wamda-settings.json")
        if let documents = legacyDocumentsURL(
            "wamda-settings.json") {
            urls.append(documents)
        }
        return urls
    }

    @discardableResult
    func exportSettingsToFile() -> URL? {
        let json = exportSettingsJSON()
        guard json.count > 2 else { return nil }
        var written: URL? = nil
        for url in Self.settingsFileURLs() {
            do {
                try json.write(to: url, atomically: true,
                               encoding: .utf8)
                // Verify the bytes landed before claiming
                // success.
                let readBack = try String(
                    contentsOf: url, encoding: .utf8)
                if readBack == json, written == nil {
                    written = url
                }
            } catch {
                continue
            }
        }
        return written
    }

    func importSettingsFromFile() throws {
        // Newest readable copy wins (Caches/App Group first,
        // legacy Documents last).
        var best: (modified: Date, text: String)? = nil
        for url in Self.settingsFileURLs() {
            guard let attributes = try? FileManager.default
                    .attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate]
                    as? Date,
                  let size = (attributes[.size] as? NSNumber)?
                    .intValue,
                  size > 2, size <= 1_000_000,
                  let text = try? String(
                    contentsOf: url, encoding: .utf8)
            else { continue }
            if best == nil || modified > best!.modified {
                best = (modified, text)
            }
        }
        guard let best else {
            throw CocoaError(.fileNoSuchFile)
        }
        try importSettingsJSON(best.text)
    }

    // MARK: Persistence

    private var lastTopShelfPublish: Date = .distantPast

    /// Coalesced persistence (items 16/17): progress ticks mutate
    /// profiles many times a minute; encoding the whole profile
    /// graph + writing backups on every tick janked the main
    /// thread. Writes coalesce over 0.4 s; `flushPersistence()`
    /// forces an immediate write (app backgrounding, structural
    /// changes). No-op until init armed persistence.
    private func persist() {
        guard isPersistenceArmed else { return }
        persistTask?.cancel()
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.flushPersistence()
        }
    }

    /// Write profiles/addons/active profile now, to defaults
    /// (compressed, aggregate-budgeted) AND the file copies,
    /// with the previous generation rotated into the backup
    /// slots. Returns false (and sets `persistenceError`) when
    /// a payload could not be verified in ANY store — the old
    /// code marked payloads written unconditionally, so a
    /// failed write was never retried and the loss only showed
    /// after the next launch. Safe to call any time.
    @discardableResult
    func flushPersistence(forceRotation: Bool = false) -> Bool {
        guard isPersistenceArmed else { return false }
        persistTask?.cancel()
        persistTask = nil
        // Evict oversized pure caches first: they share the
        // tvOS defaults budget with the data that matters.
        for cacheKey in ["wamda.ratingsCache",
                         "wamda.arabicSubtitleCache"] {
            if let data = defaults.data(forKey: cacheKey),
               data.count > 60_000 {
                defaults.removeObject(forKey: cacheKey)
            }
        }
        // Persist a pruned snapshot: runaway history/collections
        // are trimmed in the stored copy even before the next
        // in-memory prune.
        let profilesOK = save(
            profiles.map { Self.prunedProfile($0) },
            key: Keys.profiles,
            backupKey: Keys.profilesBackup,
            fileName: Keys.profilesFile,
            backupFileName: Keys.profilesBackupFile,
            forceRotation: forceRotation,
            allowOverwriteBlocked: profilesAreMeaningful,
            defaultsBudget: 260_000)
        if let previous = defaults.string(
            forKey: Keys.activeProfileID),
           previous != activeProfileID {
            defaults.set(previous,
                         forKey: Keys.activeProfileIDBackup)
        }
        defaults.set(activeProfileID, forKey: Keys.activeProfileID)
        let addonsOK = save(
            Array(addons.prefix(100)), key: Keys.addons,
            backupKey: Keys.addonsBackup,
            fileName: Keys.addonsFile,
            backupFileName: Keys.addonsBackupFile,
            forceRotation: forceRotation,
            allowOverwriteBlocked: !addons.isEmpty,
            defaultsBudget: 140_000)
        // The tiny refs list is written on every flush and is
        // never size-blocked: it alone can rebuild the add-ons.
        var refsOK = true
        if let refsData = try? JSONEncoder().encode(
            addons.prefix(100).map {
                AddonRef(manifestURL: $0.manifestURL,
                         isEnabled: $0.isEnabled)
            }) {
            defaults.set(refsData, forKey: Keys.addonRefs)
            refsOK = defaults.data(forKey: Keys.addonRefs)
                == refsData
        } else {
            refsOK = false
        }
        defaults.set(Self.persistenceSchemaVersion,
                     forKey: Keys.schemaVersion)
        _ = defaults.synchronize()
        let activeOK = defaults.string(
            forKey: Keys.activeProfileID) == activeProfileID
        let ok = profilesOK && addonsOK && refsOK && activeOK
        persistenceError = ok ? nil
            : "تعذر حفظ بعض البيانات على الجهاز — بنعيد المحاولة مع التغيير الجاي."
        publishTopShelf()
        return ok
    }

    /// True once profiles carry anything beyond a fresh
    /// default — the point where overwriting a write-blocked
    /// (undecodable) stored blob becomes safe.
    private var profilesAreMeaningful: Bool {
        if profiles.count != 1 { return true }
        guard let only = profiles.first else { return false }
        // Ignore homeRows: refreshCatalogRows() adds catalog
        // rows automatically at launch, which must not count
        // as a user change that unblocks overwriting.
        var settings = only.settings
        settings.homeRows = []
        var defaultsSettings = CustomizationSettings()
        defaultsSettings.homeRows = []
        return only.name != "راكان"
            || settings != defaultsSettings
            || !only.library.isEmpty
            || !only.watchlist.isEmpty
            || !only.continueItems.isEmpty
            || !only.collections.isEmpty
            || !only.watchedVideoIDs.isEmpty
            || !only.personalRatings.isEmpty
            || !only.verdicts.isEmpty
            || !only.progress.isEmpty
            || !only.watchHistory.isEmpty
            || only.isKidsProfile
    }

    private var topShelfPublishTask: Task<Void, Never>?

    /// Publish continue-watching to the App Group for the Top
    /// Shelf extension. Throttled to one publish per 10 s with
    /// a TRAILING edge: the old leading-edge-only throttle
    /// dropped the final state (finished last item, profile
    /// switch) and the shelf stayed stale indefinitely.
    /// Forced publishes (switch/delete/import/launch) are
    /// immediate. Items are de-duplicated per title — several
    /// episodes of one show collapse to the newest.
    func publishTopShelf(force: Bool = false) {
        let elapsed = Date().timeIntervalSince(
            lastTopShelfPublish)
        if !force, elapsed <= 10 {
            guard topShelfPublishTask == nil else { return }
            let delay = max(10 - elapsed, 0.1)
            topShelfPublishTask = Task { @MainActor [weak self] in
                try? await Task.sleep(
                    nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.topShelfPublishTask = nil
                self?.publishTopShelf(force: true)
            }
            return
        }
        topShelfPublishTask?.cancel()
        topShelfPublishTask = nil
        lastTopShelfPublish = Date()
        var seenTitles = Set<String>()
        let items = activeProfile.continueItems
            .filter { $0.progress > 0 && $0.progress < 0.95 }
            .sorted { $0.updatedAt > $1.updatedAt }
            .filter {
                seenTitles.insert(
                    $0.type + "|" + $0.metaID).inserted
            }
            .prefix(12)
            .map { item in
                TopShelfShared.Item(
                    metaID: item.metaID, type: item.type,
                    name: item.name,
                    poster: ArtworkURL.upgraded(
                        item.poster,
                        quality: settings.posterQuality,
                        kind: .backdrop),
                    progress: item.progress,
                    updatedAt: item.updatedAt)
            }
        TopShelfShared.publish(items: Array(items))
    }

    // MARK: Envelope (compressed, timestamped)

    /// On-disk/defaults wrapper. Legacy saves are bare JSON
    /// arrays (savedAt 0); v3 wraps the JSON payload,
    /// zlib-compressed when that is smaller, with the write
    /// time so the newest copy wins across stores.
    private struct PersistEnvelope: Codable {
        var v: Int
        var savedAt: Double
        var rawCount: Int
        var compressed: Bool
        var payload: String  // base64
    }

    private static func encodeEnvelope(payload: Data) -> Data? {
        let squeezed = compress(payload)
        let useCompressed = squeezed != nil
            && squeezed!.count < payload.count
        let body = useCompressed ? squeezed! : payload
        let envelope = PersistEnvelope(
            v: 3, savedAt: Date().timeIntervalSince1970,
            rawCount: payload.count, compressed: useCompressed,
            payload: body.base64EncodedString())
        return try? JSONEncoder().encode(envelope)
    }

    /// (savedAt, payload) for envelope or legacy bare JSON.
    private static func decodeEnvelope(
        _ data: Data) -> (savedAt: Double, payload: Data)? {
        if let envelope = try? JSONDecoder().decode(
            PersistEnvelope.self, from: data),
           envelope.v >= 3,
           let body = Data(base64Encoded: envelope.payload) {
            if envelope.compressed {
                guard let raw = decompress(
                    body, rawCount: envelope.rawCount) else {
                    return nil
                }
                return (envelope.savedAt, raw)
            }
            return (envelope.savedAt, body)
        }
        // Legacy bare payload (pre-v3): oldest possible.
        return (0, data)
    }

    private static func compress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var destination = Data(count: data.count + 64)
        let written = destination.withUnsafeMutableBytes {
            (dst: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes {
                (src: UnsafeRawBufferPointer) -> Int in
                guard let dstBase = dst.baseAddress?
                        .assumingMemoryBound(to: UInt8.self),
                      let srcBase = src.baseAddress?
                        .assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return compression_encode_buffer(
                    dstBase, dst.count, srcBase, data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        destination.count = written
        return destination
    }

    private static func decompress(
        _ data: Data, rawCount: Int) -> Data? {
        guard rawCount > 0, rawCount < 16_000_000 else {
            return nil
        }
        var destination = Data(count: rawCount)
        let written = destination.withUnsafeMutableBytes {
            (dst: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes {
                (src: UnsafeRawBufferPointer) -> Int in
                guard let dstBase = dst.baseAddress?
                        .assumingMemoryBound(to: UInt8.self),
                      let srcBase = src.baseAddress?
                        .assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return compression_decode_buffer(
                    dstBase, rawCount, srcBase, data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written == rawCount else { return nil }
        return destination
    }

    // MARK: Save with generation backup

    /// Total bytes our keys may occupy in the tvOS defaults
    /// domain (~512 KB recommended for the WHOLE domain). The
    /// old per-blob 340 KB budget let profiles + backup +
    /// addons + backup reach ~1.4 MB, so the domain was purged
    /// and everything reset — backups are now written only
    /// when the aggregate still fits.
    private static let defaultsAggregateBudget = 470_000

    private func defaultsBytesUsed(excluding excluded: String)
        -> Int {
        let keys = [Keys.profiles, Keys.profilesBackup,
                    Keys.addons, Keys.addonsBackup,
                    Keys.addonRefs,
                    "wamda.ratingsCache",
                    "wamda.arabicSubtitleCache"]
        return keys.filter { $0 != excluded }.reduce(0) {
            $0 + (defaults.data(forKey: $1)?.count ?? 0)
        }
    }

    /// Save one payload; true only when at least one store
    /// (defaults read-back or a file read-back) verified the
    /// exact envelope bytes. Failures leave the payload
    /// unmarked so the next flush retries, and leave a
    /// write-blocked key blocked.
    @discardableResult
    private func save<T: Encodable>(
        _ value: T, key: String, backupKey: String,
        fileName: String, backupFileName: String,
        forceRotation: Bool, allowOverwriteBlocked: Bool,
        defaultsBudget: Int) -> Bool {
        let wasBlocked = blockedPersistenceKeys.contains(key)
        if wasBlocked, !allowOverwriteBlocked {
            // Stored bytes exist but decoded nowhere and the
            // in-memory value is still a fresh default: refuse
            // to overwrite recoverable data. Not a failure.
            return true
        }
        guard let payload = try? JSONEncoder().encode(value),
              let envelope = Self.encodeEnvelope(payload: payload)
        else { return false }
        // Identical payload already verified in a store:
        // nothing to write.
        if lastWrittenPayloads[key] == payload {
            if wasBlocked {
                blockedPersistenceKeys.remove(key)
            }
            return true
        }

        // Rotate the previous generation into the backup slots
        // BEFORE overwriting — at most every 2 minutes during
        // progress churn, always on structural flushes. Only a
        // decodable previous envelope is worth keeping, and the
        // defaults backup only when the aggregate budget
        // (including the incoming primary) still fits.
        let lastRotation = lastRotationAt[key] ?? .distantPast
        if forceRotation
            || Date().timeIntervalSince(lastRotation) > 120 {
            if let previous = defaults.data(forKey: key),
               previous != envelope,
               Self.decodeEnvelope(previous) != nil {
                let projected = defaultsBytesUsed(
                    excluding: backupKey) + previous.count
                    + min(envelope.count, defaultsBudget)
                if projected <= Self.defaultsAggregateBudget {
                    defaults.set(previous, forKey: backupKey)
                    if defaults.data(forKey: backupKey)
                        != previous {
                        defaults.removeObject(forKey: backupKey)
                    }
                } else {
                    defaults.removeObject(forKey: backupKey)
                }
                lastRotationAt[key] = Date()
            }
            for url in Self.fileURLs(fileName) {
                let backupURL = url.deletingLastPathComponent()
                    .appendingPathComponent(backupFileName)
                if let previous = try? Data(contentsOf: url),
                   previous != envelope,
                   Self.decodeEnvelope(previous) != nil {
                    try? previous.write(to: backupURL,
                                        options: [.atomic])
                }
            }
        }

        var verified = false
        // Defaults copy only inside both the per-payload and
        // aggregate budgets; an oversized blob is REMOVED from
        // defaults (a purged domain loses every key, incl. the
        // tiny refs) and lives in the file copies.
        if envelope.count <= defaultsBudget,
           defaultsBytesUsed(excluding: key) + envelope.count
               <= Self.defaultsAggregateBudget {
            defaults.set(envelope, forKey: key)
            verified = defaults.data(forKey: key) == envelope
            if !verified {
                defaults.removeObject(forKey: key)
            }
        } else {
            defaults.removeObject(forKey: key)
        }
        for url in Self.fileURLs(fileName) {
            do {
                try envelope.write(to: url, options: [.atomic])
                if (try? Data(contentsOf: url)) == envelope {
                    verified = true
                }
            } catch {
                continue
            }
        }
        if verified {
            lastWrittenPayloads[key] = payload
            if wasBlocked {
                blockedPersistenceKeys.remove(key)
            }
        }
        return verified
    }

    /// Writable file locations for the second copy: Caches
    /// (always) + the App Group container (when the
    /// entitlement survived re-signing). Both are purgeable
    /// on tvOS; neither is ever the only copy.
    private static func fileURLs(_ name: String) -> [URL] {
        var urls: [URL] = []
        if let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first {
            urls.append(caches.appendingPathComponent(name))
        }
        if let group = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier:
                            Keys.appGroupID) {
            urls.append(group.appendingPathComponent(name))
        }
        return urls
    }

    private static func legacyDocumentsURL(
        _ name: String) -> URL? {
        FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first?.appendingPathComponent(name)
    }

    private static func loadAddonRefs() -> [AddonRef] {
        guard let data = UserDefaults.standard.data(
                forKey: Keys.addonRefs),
              let refs = try? JSONDecoder().decode(
                [AddonRef].self, from: data) else { return [] }
        var seen = Set<String>()
        return Array(refs.filter {
            !$0.manifestURL.isEmpty
                && seen.insert($0.manifestURL).inserted
        }.prefix(100))
    }

    /// Load the newest decodable copy from any store.
    /// `blocked` is true when bytes existed but none decoded:
    /// they are quarantined to Caches and the caller
    /// write-blocks the key (see blockedPersistenceKeys).
    private static func loadPersisted<T: Decodable>(
        _ type: T.Type, key: String, backupKey: String,
        fileName: String, backupFileName: String,
        legacyFileName: String
    ) -> (value: T?, blocked: Bool) {
        var candidates: [(savedAt: Double, payload: Data)] = []
        var sawBytes = false
        var rawCandidates: [Data] = []
        func consider(_ data: Data?) {
            guard let data, !data.isEmpty else { return }
            sawBytes = true
            rawCandidates.append(data)
            if let decoded = decodeEnvelope(data) {
                candidates.append(decoded)
            }
        }
        let defaults = UserDefaults.standard
        consider(defaults.data(forKey: key))
        consider(defaults.data(forKey: backupKey))
        for url in fileURLs(fileName) {
            consider(try? Data(contentsOf: url))
        }
        for url in fileURLs(backupFileName) {
            consider(try? Data(contentsOf: url))
        }
        if let legacy = legacyDocumentsURL(legacyFileName) {
            consider(try? Data(contentsOf: legacy))
        }
        // Newest first; a corrupt newest falls through to the
        // previous generation instead of resetting.
        for candidate in candidates.sorted(
            by: { $0.savedAt > $1.savedAt }) {
            if let decoded = decodeLossy(
                type, from: candidate.payload),
               !isSuspiciouslyEmpty(
                decoded, storedData: candidate.payload) {
                return (decoded, false)
            }
        }
        if sawBytes {
            // Quarantine the newest raw bytes for recovery;
            // never silently replaced by defaults. (The old
            // code quarantined whichever candidate came first
            // in store order, not the newest generation.)
            let newest = rawCandidates.max {
                (decodeEnvelope($0)?.savedAt ?? 0)
                    < (decodeEnvelope($1)?.savedAt ?? 0)
            }
            if let newest,
               let url = fileURLs(
                "wamda-quarantine-\(key).json").first {
                try? newest.write(to: url, options: [.atomic])
            }
            return (nil, true)
        }
        return (nil, false)
    }

    /// An empty array decoded from a non-trivial blob means every
    /// element failed lossy decoding — treat as corruption and
    /// fall through to the backup, not as "user has nothing".
    private static func isSuspiciouslyEmpty<T>(
        _ decoded: T, storedData: Data) -> Bool {
        guard storedData.count > 2 else { return false }
        if let profiles = decoded as? [Profile] {
            return profiles.isEmpty
        }
        if let addons = decoded as? [InstalledAddon] {
            return addons.isEmpty
        }
        return false
    }

    /// Decode, dropping undecodable array elements instead of
    /// failing the whole collection.
    private static func decodeLossy<T: Decodable>(
        _ type: T.Type, from data: Data) -> T? {
        if let direct = try? JSONDecoder().decode(type, from: data) {
            return direct
        }
        // [Profile] / [InstalledAddon] element-lossy fallback.
        if type == [Profile].self,
           let lossy = try? JSONDecoder().decode(
            LossyArray<Profile>.self, from: data) {
            return lossy.elements as? T
        }
        if type == [InstalledAddon].self,
           let lossy = try? JSONDecoder().decode(
            LossyArray<InstalledAddon>.self, from: data) {
            return lossy.elements as? T
        }
        return nil
    }

    // MARK: Server memory / smart skip learning
    // (Guest mode was removed: the profile switcher now lists
    // the other profiles instead. `isGuestMode`/`exitGuestMode`
    // remain only so RootView's guest bar compiles and stays
    // permanently hidden -- nothing sets the flag any more, so
    // the write guards keyed on it are inert.)

    func exitGuestMode() {
        isGuestMode = false
        noteUserActivity()
    }

    // MARK: Screensaver idle activity

    /// Record user activity (focus move, tap, playback start).
    /// Throttled to one publish per 5 s.
    func noteUserActivity() {
        let now = Date()
        guard now.timeIntervalSince(lastActivityAt) > 5 else {
            return
        }
        lastActivityAt = now
    }
    /// Alias with screensaver naming for RootView.
    func resetIdleTimer() { noteUserActivity() }
    var idleSeconds: TimeInterval {
        Date().timeIntervalSince(lastActivityAt)
    }
    /// True when the screensaver should show: enabled, idle long
    /// enough, and nothing playing.
    var screensaverDue: Bool {
        let minutes = settings.screensaverMinutes
        return minutes > 0 && !isPlaybackActive
            && idleSeconds >= Double(minutes) * 60
    }

    func rememberServer(metaID: String, addonName: String,
                        info: StreamInfo, subtitleLanguage: String?) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            if profile.serverMemory[metaID] == nil,
               profile.serverMemory.count >= 500,
               let oldest = profile.serverMemory.min(by: {
                   $0.value.updatedAt < $1.value.updatedAt
               })?.key {
                profile.serverMemory.removeValue(forKey: oldest)
            }
            let previous = profile.serverMemory[metaID]
            profile.serverMemory[metaID] = ServerMemory(
                signature: StreamRanker.signature(
                    addonName: addonName, info: info),
                addonName: addonName,
                audioLabel: info.audioLabel.isEmpty
                    ? nil : info.audioLabel,
                subtitleLanguage: subtitleLanguage
                    ?? previous?.subtitleLanguage,
                subtitleURL: previous?.subtitleURL,
                subtitleLabel: previous?.subtitleLabel)
        }
    }

    /// Best-known type for a metaID from a profile's local
    /// collections (ratings push needs it; a tmdb id alone
    /// does not say movie vs series).
    func knownType(metaID: String,
                   profileID: String? = nil) -> String? {
        guard let profile = profiles.first(where: {
            $0.id == (profileID ?? activeProfileID)
        }) else { return nil }
        if let item = (profile.watchlist + profile.library)
            .first(where: { $0.metaID == metaID }) {
            return item.type
        }
        if let item = profile.continueItems
            .first(where: { $0.metaID == metaID }) {
            return item.type
        }
        for collection in profile.collections {
            if let item = collection.items.first(
                where: { $0.metaID == metaID }) {
                return item.type
            }
        }
        if let event = profile.watchHistory.last(
            where: { $0.metaID == metaID }) {
            return event.type
        }
        // Typed rating keys remember the type even when the
        // title is in no collection.
        if profile.personalRatings[
            Self.ratingKey(metaID: metaID, type: "series")] != nil {
            return "series"
        }
        if profile.personalRatings[
            Self.ratingKey(metaID: metaID, type: "movie")] != nil {
            return "movie"
        }
        return nil
    }

    func serverMemory(metaID: String) -> ServerMemory? {
        activeProfile.serverMemory[metaID]
    }

    /// Remember the chosen subtitle file for a title (server memory),
    /// preserving any remembered server signature.
    func rememberSubtitleChoice(metaID: String,
                                subtitle: AddonSubtitle?) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            if profile.serverMemory[metaID] == nil,
               profile.serverMemory.count >= 500,
               let oldest = profile.serverMemory.min(by: {
                   $0.value.updatedAt < $1.value.updatedAt
               })?.key {
                profile.serverMemory.removeValue(forKey: oldest)
            }
            var memory = profile.serverMemory[metaID]
                ?? ServerMemory(signature: "", addonName: "")
            memory.subtitleURL = subtitle?.url
            memory.subtitleLabel = subtitle?.pickerLabel
            memory.subtitleLanguage = subtitle?.lang
                ?? memory.subtitleLanguage
            memory.updatedAt = Date().timeIntervalSince1970
            profile.serverMemory[metaID] = memory
        }
    }

    /// Averaged mark update: first sample sets the mark, later
    /// samples pull it toward the new landing point.
    private static func averaged(_ existing: Double?, samples: Int,
                                 _ value: Double) -> Double {
        guard let existing, samples > 0 else { return value }
        return (existing * Double(samples) + value) / Double(samples + 1)
    }

    /// Learn recap (الملخص / previously-on) end: user skipped/seeked
    /// forward from the very start and landed at `landedSeconds`.
    func learnRecapEnd(showID: String, landedSeconds: Double) {
        guard !isGuestMode, settings.smartSkipEnabled,
              settings.skipRecapEnabled,
              landedSeconds > 5, landedSeconds < 300 else { return }
        updateActiveProfile { profile in
            var marks = profile.skipMarks[showID] ?? SkipMarks()
            marks.recapEndSeconds = Self.averaged(
                marks.recapEndSeconds, samples: marks.recapSamples,
                landedSeconds)
            marks.recapSamples += 1
            profile.skipMarks[showID] = marks
        }
    }

    /// Learn intro (المقدمة) end: user skipped/seeked forward early
    /// in an episode and landed at `landedSeconds`.
    func learnIntroEnd(showID: String, landedSeconds: Double) {
        guard !isGuestMode, settings.smartSkipEnabled,
              settings.skipIntroEnabled,
              landedSeconds > 5, landedSeconds < 600 else { return }
        updateActiveProfile { profile in
            var marks = profile.skipMarks[showID] ?? SkipMarks()
            marks.introEndSeconds = Self.averaged(
                marks.introEndSeconds, samples: marks.introSamples,
                landedSeconds)
            marks.introSamples += 1
            marks.samples = marks.introSamples
            profile.skipMarks[showID] = marks
        }
    }

    /// Learn outro (النهاية) start: user seeked/skipped near the end.
    func learnOutroStart(showID: String, secondsBeforeEnd: Double) {
        guard !isGuestMode, settings.smartSkipEnabled,
              settings.skipOutroEnabled,
              secondsBeforeEnd > 5, secondsBeforeEnd < 900 else {
            return
        }
        updateActiveProfile { profile in
            var marks = profile.skipMarks[showID] ?? SkipMarks()
            marks.outroStartBeforeEndSeconds = Self.averaged(
                marks.outroStartBeforeEndSeconds,
                samples: marks.outroSamples, secondsBeforeEnd)
            marks.outroSamples += 1
            profile.skipMarks[showID] = marks
        }
    }

    func skipMarks(showID: String) -> SkipMarks? {
        activeProfile.skipMarks[showID]
    }
}
