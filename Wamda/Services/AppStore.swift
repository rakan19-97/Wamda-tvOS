import Combine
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
            guard !isSwitchingProfile else { return }
            if let index = profiles.firstIndex(where: { $0.id == activeProfileID }) {
                // Avoid a persist loop: write through without re-triggering
                // profiles.didSet more than necessary.
                var updated = profiles
                updated[index].settings = settings
                profiles = updated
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
    @Published private(set) var lastActivityAt = Date()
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
        if posterFrames.count > 400 { posterFrames.removeAll() }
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
        let configured = Set(settings.homeRows.map(\.id))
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
                guard !configured.contains(rowID) else { continue }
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
        static let activeProfileID = "wamda.activeProfileID"
        static let addons = "wamda.addons"
        static let schemaVersion = "wamda.persistenceSchemaVersion"
        // Last-good JSON backups in Documents (same container).
        static let profilesBackup = "wamda-backup-profiles.json"
        static let addonsBackup = "wamda-backup-addons.json"
    }
    /// Current persistence schema; stamped on every flush.
    static let persistenceSchemaVersion = 2
    /// False until init finishes loading; persist() is a no-op
    /// before that, so defaults can never overwrite stored data.
    private var isPersistenceArmed = false
    private var persistTask: Task<Void, Never>?
    private var lastBackupHashes: [String: Int] = [:]

    init() {
        // Item 16 load order: UserDefaults blob -> Documents
        // last-good backup -> fresh default. A blob that exists but
        // cannot decode is quarantined to Documents BEFORE anything
        // can overwrite it, never silently replaced by defaults.
        let storedProfiles = Self.loadWithBackup(
            [Profile].self, key: Keys.profiles,
            backupName: Keys.profilesBackup) ?? []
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
        let loadedActive = defaults.string(forKey: Keys.activeProfileID)
        let active = loadedProfiles.first { $0.id == loadedActive } ?? loadedProfiles[0]

        // Assign backing values directly to avoid didSet during init.
        self.profiles = loadedProfiles
        self.activeProfileID = active.id
        self.settings = active.settings
        var seenAddonURLs: Set<String> = []
        self.addons = (Self.loadWithBackup(
            [InstalledAddon].self, key: Keys.addons,
            backupName: Keys.addonsBackup) ?? [])
            .filter {
                !$0.manifestURL.isEmpty
                    && seenAddonURLs.insert($0.manifestURL).inserted
            }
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
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        isSwitchingProfile = true
        kidsSettingsUnlocked = false
        activeProfileID = id
        settings = profile.settings
        isSwitchingProfile = false
        refreshCatalogRows()
        noteUserActivity()
        persist()
    }

    func addProfile(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        // Auto-assign the next unused built-in avatar (صور تلقائية).
        let used = Set(profiles.map { $0.avatarID })
        let avatar = ProfileAvatars.nextUnused(usedIDs: used)
        profiles.append(Profile(name: trimmed, avatarID: avatar.id))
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
            if parts.count >= 2 {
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
        guard profiles.count > 1 else { return }
        ProfileSecurity.removePIN(profileID: id)
        profiles.removeAll { $0.id == id }
        if activeProfileID == id, let first = profiles.first {
            switchProfile(to: first.id)
        }
    }

    // MARK: Library & watched state (active profile)

    func isInLibrary(metaID: String) -> Bool {
        activeProfile.library.contains { $0.metaID == metaID }
    }

    func toggleLibrary(_ item: MediaCollection.Item) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            if let index = profile.library.firstIndex(where: { $0.metaID == item.metaID }) {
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
        let isNewMark = watched && !isWatched(videoID: videoID)
        updateActiveProfile { profile in
            if watched {
                if !profile.watchedVideoIDs.contains(videoID) {
                    profile.watchedVideoIDs.append(videoID)
                }
                // Finished titles leave continue-watching.
                profile.continueItems.removeAll { $0.videoID == videoID }
            } else {
                profile.watchedVideoIDs.removeAll { $0 == videoID }
            }
        }
        // Push the mark to Trakt once (not on every progress tick).
        if isNewMark {
            trakt.pushWatched(identity: TraktIdentity.parse(
                videoID: videoID, metaID: metaID, type: type))
        }
    }

    func setProgress(videoID: String, fraction: Double,
                     metaID: String? = nil, type: String = "movie",
                     name: String? = nil, poster: String? = nil) {
        guard !isGuestMode else { return }
        let clamped = min(max(fraction, 0), 1)
        let now = Date().timeIntervalSince1970
        updateActiveProfile { profile in
            profile.progress[videoID] = clamped
            profile.progressUpdatedAt[videoID] = now
            if clamped > 0, clamped < 0.95 {
                let item = ContinueItem(
                    videoID: videoID,
                    metaID: metaID ?? videoID,
                    type: type,
                    name: name ?? profile.continueItems
                        .first { $0.videoID == videoID }?.name ?? videoID,
                    poster: poster ?? profile.continueItems
                        .first { $0.videoID == videoID }?.poster,
                    progress: clamped,
                    updatedAt: now)
                if let index = profile.continueItems.firstIndex(
                    where: { $0.videoID == videoID }) {
                    profile.continueItems[index] = item
                } else {
                    profile.continueItems.append(item)
                }
            }
        }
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
        let adding = !isInMyList(metaID: item.metaID)
        var stamped = item
        if stamped.addedAt == nil {
            stamped.addedAt = Date().timeIntervalSince1970
        }
        updateActiveProfile { profile in
            if adding {
                if !profile.library.contains(
                    where: { $0.metaID == item.metaID }) {
                    profile.library.append(stamped)
                }
                if !profile.watchlist.contains(
                    where: { $0.metaID == item.metaID }) {
                    profile.watchlist.append(stamped)
                }
            } else {
                profile.library.removeAll { $0.metaID == item.metaID }
                profile.watchlist.removeAll { $0.metaID == item.metaID }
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
        where seen.insert(item.metaID).inserted {
            result.append(item)
        }
        return result
    }

    func toggleWatchlist(_ item: MediaCollection.Item) {
        let adding = !isInWatchlist(metaID: item.metaID)
        updateActiveProfile { profile in
            if adding {
                profile.watchlist.append(item)
            } else {
                profile.watchlist.removeAll { $0.metaID == item.metaID }
                profile.watchlistSyncedIDs.removeAll {
                    $0 == item.metaID
                }
            }
        }
        trakt.pushWatchlistChange(
            metaID: item.metaID, type: item.type, added: adding)
    }

    /// Merge the Trakt watchlist: remote removals (previously synced,
    /// now gone) drop locally; remote additions appear locally;
    /// returns local items Trakt has not seen (caller pushes them).
    func applyTraktWatchlist(remote: [MediaCollection.Item])
        -> [MediaCollection.Item] {
        var unsynced: [MediaCollection.Item] = []
        updateActiveProfile { profile in
            let remoteIDs = Set(remote.map { $0.metaID })
            let previouslySynced = Set(profile.watchlistSyncedIDs)
            profile.watchlist.removeAll {
                previouslySynced.contains($0.metaID)
                    && !remoteIDs.contains($0.metaID)
            }
            for item in remote
            where !profile.watchlist.contains(
                where: { $0.metaID == item.metaID }) {
                profile.watchlist.append(item)
            }
            // Keep local names/posters where Trakt only gave an id.
            profile.watchlistSyncedIDs = Array(remoteIDs)
            unsynced = profile.watchlist.filter {
                !remoteIDs.contains($0.metaID)
            }
        }
        return unsynced
    }

    func markWatchlistSynced(metaID: String, synced: Bool) {
        updateActiveProfile { profile in
            if synced {
                if !profile.watchlistSyncedIDs.contains(metaID) {
                    profile.watchlistSyncedIDs.append(metaID)
                }
            } else {
                profile.watchlistSyncedIDs.removeAll { $0 == metaID }
            }
        }
    }

    // MARK: Personal star rating (تقييمي, Trakt-synced)

    func personalRating(metaID: String) -> Int? {
        activeProfile.personalRatings[metaID]
    }

    /// Set/clear the personal 1...5 star rating; pushes to Trakt
    /// immediately (rating = stars x 2 on Trakt's 1...10 scale).
    func setPersonalRating(metaID: String, type: String, stars: Int?) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            if let stars {
                profile.personalRatings[metaID] = min(max(stars, 1), 5)
            } else {
                profile.personalRatings.removeValue(forKey: metaID)
            }
        }
        trakt.pushPersonalRating(metaID: metaID, type: type, stars: stars)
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
            if let verdict {
                profile.verdicts[metaID] = verdict
                profile.personalRatings[metaID] =
                    verdict.starsEquivalent
            } else {
                profile.verdicts.removeValue(forKey: metaID)
                profile.personalRatings.removeValue(forKey: metaID)
            }
        }
        trakt.pushPersonalRating(metaID: metaID, type: type,
                                 stars: verdict?.starsEquivalent)
    }

    /// Merge ratings pulled from Trakt (remote wins for titles it
    /// knows; local-only ratings are pushed up by the caller).
    /// Verdicts mirror the remote stars (4-5 like, 1-2 dislike,
    /// 3 = no verdict) so a verdict set in Infuse/Trakt shows here.
    func applyTraktRatings(remote: [String: Int]) -> [String: Int] {
        var localOnly: [String: Int] = [:]
        updateActiveProfile { profile in
            for (metaID, stars) in remote {
                profile.personalRatings[metaID] = stars
                if let verdict = PersonalVerdict(stars: stars) {
                    profile.verdicts[metaID] = verdict
                } else {
                    profile.verdicts.removeValue(forKey: metaID)
                }
            }
            localOnly = profile.personalRatings.filter {
                remote[$0.key] == nil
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
            profile.subtitleOffsetsMs[videoID] = subtitleMs
            profile.audioOffsetsMs[videoID] = audioMs
        }
    }

    /// Record a finished internal-playback session for statistics.
    func recordWatchSession(videoID: String, metaID: String?,
                            type: String, name: String,
                            genres: [String], seconds: Double,
                            completed: Bool) {
        guard !isGuestMode, seconds >= 20 || completed else { return }
        updateActiveProfile { profile in
            profile.watchHistory.append(WatchEvent(
                videoID: videoID, metaID: metaID ?? videoID,
                type: type, name: name, genres: genres,
                seconds: seconds, completed: completed))
            // Cap history so persistence stays light.
            if profile.watchHistory.count > 500 {
                profile.watchHistory.removeFirst(
                    profile.watchHistory.count - 500)
            }
        }
    }

    // MARK: Trakt pull merge (newest wins)

    /// Merges Trakt /sync/playback + /sync/watched/* payloads into the
    /// active profile. Playback progress applies only when Trakt's
    /// paused_at is newer than the local write; watched marks clear
    /// stale progress. Items without IMDb/TMDB ids are skipped.
    func applyTraktPull(playback: [[String: Any]],
                        watchedMovies: [[String: Any]],
                        watchedShows: [[String: Any]]) {
        updateActiveProfile { profile in
            for entry in playback {
                guard let parsed = Self.parseTraktPlayback(entry) else {
                    continue
                }
                let videoID = parsed.identity.localVideoID
                let localAt = profile.progressUpdatedAt[videoID] ?? 0
                guard parsed.pausedAt >= localAt else { continue }
                profile.progress[videoID] = parsed.fraction
                profile.progressUpdatedAt[videoID] = parsed.pausedAt
                let item = ContinueItem(
                    videoID: videoID,
                    metaID: parsed.identity.localMetaID,
                    type: parsed.identity.kind == .episode
                        ? "series" : "movie",
                    name: parsed.name,
                    poster: profile.continueItems
                        .first { $0.videoID == videoID }?.poster,
                    progress: parsed.fraction,
                    updatedAt: parsed.pausedAt)
                if let index = profile.continueItems.firstIndex(
                    where: { $0.videoID == videoID }) {
                    profile.continueItems[index] = item
                } else {
                    profile.continueItems.append(item)
                }
            }

            for entry in watchedMovies {
                guard let movie = entry["movie"] as? [String: Any],
                      let identity = Self.identity(from: movie)
                else { continue }
                Self.applyWatched(identity.localVideoID,
                                  at: Self.epoch(entry["last_watched_at"]),
                                  to: &profile)
            }
            for entry in watchedShows {
                guard let show = entry["show"] as? [String: Any],
                      let showIdentity = Self.identity(from: show)
                else { continue }
                for season in entry["seasons"] as? [[String: Any]] ?? [] {
                    guard let seasonNumber =
                        (season["number"] as? NSNumber)?.intValue
                    else { continue }
                    for episode in season["episodes"]
                        as? [[String: Any]] ?? [] {
                        guard let episodeNumber =
                            (episode["number"] as? NSNumber)?.intValue
                        else { continue }
                        let identity = TraktIdentity(
                            kind: .episode, imdb: showIdentity.imdb,
                            tmdb: showIdentity.tmdb,
                            season: seasonNumber, episode: episodeNumber)
                        Self.applyWatched(
                            identity.localVideoID,
                            at: Self.epoch(episode["last_watched_at"])
                                ?? Self.epoch(entry["last_watched_at"]),
                            to: &profile)
                    }
                }
            }

            profile.continueItems.sort { $0.updatedAt > $1.updatedAt }
        }
    }

    private static func applyWatched(_ videoID: String, at: Double?,
                                     to profile: inout Profile) {
        if !profile.watchedVideoIDs.contains(videoID) {
            profile.watchedVideoIDs.append(videoID)
        }
        // Clear progress only when the watch is at least as new as the
        // saved position (a rewatch in progress stays in the row).
        let progressAt = profile.progressUpdatedAt[videoID] ?? 0
        if (at ?? .infinity) >= progressAt {
            profile.progress.removeValue(forKey: videoID)
            profile.progressUpdatedAt.removeValue(forKey: videoID)
            profile.continueItems.removeAll { $0.videoID == videoID }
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

    private static func epoch(_ value: Any?) -> Double? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime,
                                   .withFractionalSeconds]
        if let date = formatter.date(from: text) {
            return date.timeIntervalSince1970
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)?.timeIntervalSince1970
    }

    private func updateActiveProfile(_ mutate: (inout Profile) -> Void) {
        guard let index = profiles.firstIndex(where: { $0.id == activeProfileID }) else { return }
        var updated = profiles
        mutate(&updated[index])
        profiles = updated
    }

    // MARK: Add-ons

    /// Import an add-on by manifest URL. This is the working path until
    /// Stremio/Nuvio account sync is verified and implemented.
    func importAddon(manifestURL rawURL: String) async throws {
        let url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let manifest = try await AddonClient().fetchManifest(manifestURL: url)
        // AppStore is @MainActor, so this async method already
        // resumes on the main actor after the await above.
        let addon = InstalledAddon(manifestURL: url, manifest: manifest)
        if let index = addons.firstIndex(where: { $0.manifestURL == url }) {
            addons[index] = addon
        } else {
            addons.append(addon)
        }
        ensureCatalogRows(for: addon)
    }

    func removeAddon(manifestURL: String) {
        addons.removeAll { $0.manifestURL == manifestURL }
        // Rows go from EVERY profile, not just the active one —
        // dead rows in other profiles rendered as empty/missing
        // Home sections (item 18).
        mutateAllProfiles { profile in
            profile.settings.homeRows.removeAll {
                $0.addonManifestURL == manifestURL
            }
        }
    }

    func setAddonEnabled(manifestURL: String, enabled: Bool) {
        guard let index = addons.firstIndex(where: { $0.manifestURL == manifestURL }) else { return }
        addons[index].isEnabled = enabled
        if enabled { refreshCatalogRows() }
    }

    /// Home rows for every enabled add-on catalog, in EVERY
    /// profile (item 18). Called on launch, add-on import/enable,
    /// and profile switch. Existing rows (order, hidden state) are
    /// preserved; only missing rows are appended. Catalogs that
    /// require an extra cannot load bare and are skipped.
    func refreshCatalogRows() {
        mutateAllProfiles { profile in
            let configured = Set(profile.settings.homeRows.map(\.id))
            for addon in enabledAddons {
                for catalog in addon.manifest.catalogs ?? [] {
                    let requiresExtra = catalog.extra?.contains {
                        $0.isRequired == true
                    } ?? false
                    if requiresExtra { continue }
                    let rowID = "catalog|\(addon.manifestURL)"
                        + "|\(catalog.type)|\(catalog.id)"
                    guard !configured.contains(rowID) else { continue }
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

    // MARK: Settings import / export

    /// Export active profile settings as pretty JSON (no secrets included).
    func exportSettingsJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(settings),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    enum SettingsImportError: LocalizedError {
        case empty
        case notSettings
        var errorDescription: String? {
            switch self {
            case .empty:
                return "الملف فارغ — ما تم استيراد شيء وإعداداتك مثل ما هي."
            case .notSettings:
                return "هذا الملف ما يحتوي إعدادات Wamda صالحة — ما تم تغيير شيء."
            }
        }
    }

    /// Import settings JSON. Empty/invalid/non-settings payloads
    /// are rejected WITHOUT touching current settings (item 9):
    /// the tolerant decoder would otherwise turn `{}` into full
    /// defaults and wipe the user's setup. A payload without
    /// homeRows keeps the current rows (item 18).
    func importSettingsJSON(_ text: String) throws {
        let trimmed = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "{}", trimmed != "[]"
        else { throw SettingsImportError.empty }
        guard let object = try? JSONSerialization.jsonObject(
                with: Data(trimmed.utf8)) as? [String: Any],
              !object.isEmpty else {
            throw SettingsImportError.notSettings
        }
        // Must look like Wamda settings, not any JSON object.
        let knownKeys: Set<String> = [
            "language", "theme", "accentHex", "navigationStyle",
            "homeRows", "fontChoice", "textSizePercent",
            "settingsSchemaVersion", "posterShape", "playerPreference"
        ]
        guard !knownKeys.isDisjoint(with: object.keys) else {
            throw SettingsImportError.notSettings
        }
        var decoded = try JSONDecoder().decode(
            CustomizationSettings.self, from: Data(trimmed.utf8))
        if object["homeRows"] == nil {
            decoded.homeRows = settings.homeRows
        }
        settings = decoded
        refreshCatalogRows()
    }

    /// Also write the export to Documents/wamda-settings.json so it can be
    /// pulled off the device; import reads the same file back if present.
    @discardableResult
    func exportSettingsToFile() -> URL? {
        guard let dir = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let url = dir.appendingPathComponent("wamda-settings.json")
        do {
            try exportSettingsJSON().write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    func importSettingsFromFile() throws {
        guard let dir = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        let url = dir.appendingPathComponent("wamda-settings.json")
        let text = try String(contentsOf: url, encoding: .utf8)
        try importSettingsJSON(text)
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

    /// Write profiles/addons/active profile now, plus last-good
    /// JSON backups in Documents. Safe to call any time.
    func flushPersistence() {
        guard isPersistenceArmed else { return }
        persistTask?.cancel()
        persistTask = nil
        save(profiles, key: Keys.profiles,
             backupName: Keys.profilesBackup)
        defaults.set(activeProfileID, forKey: Keys.activeProfileID)
        save(addons, key: Keys.addons, backupName: Keys.addonsBackup)
        defaults.set(Self.persistenceSchemaVersion,
                     forKey: Keys.schemaVersion)
        publishTopShelf()
    }

    /// Publish continue-watching to the App Group for the Top Shelf
    /// extension (throttled; no-op if the group is unavailable).
    func publishTopShelf(force: Bool = false) {
        guard force
            || Date().timeIntervalSince(lastTopShelfPublish) > 10
        else { return }
        lastTopShelfPublish = Date()
        let items = activeProfile.continueItems
            .filter { $0.progress > 0 && $0.progress < 0.95 }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(12)
            .map { item in
                TopShelfShared.Item(
                    metaID: item.metaID, type: item.type,
                    name: item.name,
                    poster: ArtworkURL.upgraded(
                        item.poster, quality: settings.posterQuality,
                        kind: .backdrop),
                    progress: item.progress,
                    updatedAt: item.updatedAt)
            }
        TopShelfShared.publish(items: Array(items))
    }

    private func save<T: Encodable>(_ value: T, key: String,
                                    backupName: String) {
        guard let data = try? JSONEncoder().encode(value) else {
            return
        }
        defaults.set(data, forKey: key)
        // Last-good backup in Documents, written only when the
        // blob actually changed.
        let hash = data.hashValue
        guard lastBackupHashes[backupName] != hash,
              let url = Self.documentsURL(backupName) else { return }
        lastBackupHashes[backupName] = hash
        try? data.write(to: url, options: [.atomic])
    }

    private static func documentsURL(_ name: String) -> URL? {
        FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first?.appendingPathComponent(name)
    }

    /// Load a persisted blob: UserDefaults first (lossy for
    /// arrays), then the Documents last-good backup. A blob that
    /// exists but decodes neither way is quarantined to
    /// Documents/wamda-quarantine-<key>.json so the raw bytes
    /// survive for recovery instead of being overwritten by
    /// defaults on the next persist (item 16).
    private static func loadWithBackup<T: Decodable>(
        _ type: T.Type, key: String, backupName: String) -> T? {
        let stored = UserDefaults.standard.data(forKey: key)
        if let stored, let decoded = decodeLossy(type, from: stored),
           !isSuspiciouslyEmpty(decoded, storedData: stored) {
            return decoded
        }
        if let url = documentsURL(backupName),
           let backup = try? Data(contentsOf: url),
           let decoded = decodeLossy(type, from: backup) {
            // Restore the good copy into UserDefaults.
            UserDefaults.standard.set(backup, forKey: key)
            return decoded
        }
        if let stored, !stored.isEmpty,
           let url = documentsURL(
            "wamda-quarantine-\(key).json") {
            try? stored.write(to: url, options: [.atomic])
        }
        return nil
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

    /// Best-known type for a metaID from local collections.
    func knownType(metaID: String) -> String? {
        if let item = myListItems.first(where: { $0.metaID == metaID }) {
            return item.type
        }
        if let item = activeProfile.continueItems
            .first(where: { $0.metaID == metaID }) {
            return item.type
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
