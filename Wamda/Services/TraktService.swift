import CryptoKit
import Foundation

// MARK: - Trakt sync (progress + watched history bridge Wamda <-> Infuse)
//
// Infuse syncs watched history and playback progress with Trakt natively
// (two-way sync needs Infuse Pro; the free tier sends to Trakt). So
// Wamda becomes a full Trakt citizen and progress flows
// Wamda <-> Trakt <-> Infuse:
//
// - Wamda scrobbles internal playback (/scrobble/start|pause|stop) and
//   pushes "mark watched" to /sync/history.
// - Wamda pulls /sync/playback + /sync/watched/* on launch, on entering
//   Home, on returning from Infuse, before sending a stream to Infuse,
//   and on manual "زامن الآن" — merging newest-wins into local
//   continue-watching / watched state.
// - Before handing a stream to Infuse, the latest Trakt position for
//   that item is passed as Infuse's resume position.
//
// Auth (item 17): the user creates his own Trakt API app and
// enters ONLY its Client ID in the Sync section — Trakt has
// deprecated the Client Secret for user sign-in in favour of
// PKCE, and new apps may not even receive a secret. The secret
// field stays as an optional legacy fallback: when present it
// is sent, when absent nothing requires it. No credentials are
// embedded in the app.
// - Primary TV flow: device-code OAuth on the auth host
//   (POST https://auth.trakt.tv/oauth/device/code, user enters
//   the code at the verification URL, poll
//   POST https://auth.trakt.tv/oauth/device/token) with
//   client_id only (+ legacy secret only if the user saved one).
// - PKCE (S256) authorization-code flow is implemented below
//   (authorize URL builder + code exchange with code_verifier,
//   never a secret) for any surface that can open a browser
//   and receive the redirect.
// - Refresh sends the secret only when one is stored.
// Access/refresh tokens and any legacy secret live in the
// Keychain only. API base https://api.trakt.tv with headers
// trakt-api-version: 2, trakt-api-key: <client_id>,
// Authorization: Bearer <access_token>. OAuth routes go to
// https://auth.trakt.tv per current Trakt docs (the old code
// posted them to the API host).
//
// Identity mapping is strict: only IMDb (tt…) and TMDB (tmdb:…) ids
// from add-on meta/video ids are mapped, including episode ids like
// tt…:season:episode. Anything else is skipped (never title-guessed)
// and noted in the sync status.

/// A Trakt-mappable identity derived from add-on ids.
struct TraktIdentity: Equatable {
    enum Kind { case movie, episode }
    var kind: Kind
    /// Trakt ids object, e.g. ["imdb": "tt0133093"] or ["tmdb": 603].
    var ids: [String: Any] {
        var dict: [String: Any] = [:]
        if let imdb { dict["imdb"] = imdb }
        if let tmdb { dict["tmdb"] = tmdb }
        return dict
    }
    var imdb: String?
    var tmdb: Int?
    var season: Int?
    var episode: Int?
    /// Canonical local video id (imdb preferred, else tmdb:…).
    var localVideoID: String {
        let base = imdb ?? "tmdb:\(tmdb ?? 0)"
        if kind == .episode, let season, let episode {
            return "\(base):\(season):\(episode)"
        }
        return base
    }
    var localMetaID: String { imdb ?? "tmdb:\(tmdb ?? 0)" }

    /// Every local id spelling of this same title/episode.
    /// A title known as tt… in one add-on and tmdb:… in another
    /// is ONE title; merges must fold the alias spellings
    /// together instead of duplicating watched/progress rows.
    var allLocalMetaIDs: [String] {
        var ids: [String] = []
        if let imdb { ids.append(imdb) }
        if let tmdb { ids.append("tmdb:\(tmdb)") }
        return ids
    }
    var allLocalVideoIDs: [String] {
        allLocalMetaIDs.map { base in
            if kind == .episode, let season, let episode {
                return "\(base):\(season):\(episode)"
            }
            return base
        }
    }

    /// Strict IMDb id: "tt" + 7...10 digits, lowercased.
    /// The old check accepted tt1 / tt000000000000, which
    /// Trakt rejects as malformed on every push.
    static func normalizedIMDb(_ raw: String) -> String? {
        let id = raw.trimmingCharacters(in: .whitespaces)
            .lowercased()
        guard id.hasPrefix("tt") else { return nil }
        let digits = id.dropFirst(2)
        guard (7...10).contains(digits.count),
              digits.allSatisfy({ $0.isNumber }) else { return nil }
        return id
    }

    /// Strict TMDB id from a "tmdb:<digits>" spelling: positive,
    /// no sign, no leading-zero alias of another spelling.
    static func normalizedTMDB(_ raw: String) -> Int? {
        let id = raw.trimmingCharacters(in: .whitespaces)
            .lowercased()
        guard id.hasPrefix("tmdb:") else { return nil }
        let digits = id.dropFirst(5)
        guard !digits.isEmpty, digits.count <= 10,
              digits.allSatisfy({ $0.isNumber }),
              let value = Int(digits), value > 0 else { return nil }
        return value
    }

    /// Parses add-on ids. `videoID` is the playable item (episode id
    /// for series), `metaID` the title id, `type` movie/series.
    static func parse(videoID: String, metaID: String?,
                      type: String) -> TraktIdentity? {
        let isSeries = type == "series"
        let video = parseSingle(videoID, isSeries: isSeries)
        // Meta parsed as a bare title for namespace combining:
        // a bare show id (tt…) must still contribute its id to
        // a tmdb:… episode identity, even though it cannot
        // stand alone as an episode.
        let meta = metaID.flatMap {
            $0 == videoID ? nil : parseSingle($0, isSeries: false)
        }
        // Combine namespaces when the playable id carries one
        // (tmdb:1399:1:2) and the title id the other
        // (tt0944947): Trakt gets both ids and local merges can
        // fold either spelling. Conflicting same-namespace ids
        // trust the playable video id.
        if var video {
            if video.imdb == nil { video.imdb = meta?.imdb }
            if video.tmdb == nil { video.tmdb = meta?.tmdb }
            return video
        }
        // A bare series meta id has no episode coordinates and
        // cannot stand alone; a movie meta id (or an episode
        // meta id) is a valid fallback when the video id is
        // unmappable.
        if isSeries, meta?.kind != .episode { return nil }
        return meta
    }

    private static func parseSingle(_ raw: String,
                                    isSeries: Bool) -> TraktIdentity? {
        let id = raw.trimmingCharacters(in: .whitespaces)
        // Episode forms: tt0133093:1:2  or  tmdb:1399:1:2
        let parts = id.split(separator: ":").map(String.init)
        if parts.count >= 3,
           let season = Int(parts[parts.count - 2]),
           let episode = Int(parts[parts.count - 1]),
           // Season 0 = specials (valid); episode 0 / negative
           // or absurd coordinates are corrupt add-on data and
           // Trakt rejects the whole scrobble for them.
           (0...100).contains(season),
           (1...10_000).contains(episode) {
            let base = parts.dropLast(2).joined(separator: ":")
            if let baseIdentity = parseBase(base) {
                return TraktIdentity(
                    kind: .episode, imdb: baseIdentity.imdb,
                    tmdb: baseIdentity.tmdb,
                    season: season, episode: episode)
            }
        }
        guard let base = parseBase(id) else { return nil }
        // A bare show id with no episode coordinates cannot scrobble
        // as an episode; treat series titles as unmappable here.
        if isSeries { return nil }
        return TraktIdentity(kind: .movie, imdb: base.imdb,
                             tmdb: base.tmdb, season: nil, episode: nil)
    }

    private static func parseBase(_ id: String)
        -> (imdb: String?, tmdb: Int?)? {
        if let imdb = normalizedIMDb(id) {
            return (imdb, nil)
        }
        if let tmdb = normalizedTMDB(id) {
            return (nil, tmdb)
        }
        return nil
    }

    /// Identity from a Trakt ids object in API responses.
    static func fromTraktIDs(imdb: String?, tmdb: Int?,
                             season: Int? = nil,
                             episode: Int? = nil) -> TraktIdentity? {
        // Drop whichever id is malformed, keep the valid one:
        // one bad field in a Trakt payload must not lose the
        // whole title, and a malformed id must never be stored
        // locally or pushed back.
        let validIMDb = imdb.flatMap { normalizedIMDb($0) }
        let validTMDB = tmdb.flatMap { $0 > 0 ? $0 : nil }
        guard validIMDb != nil || validTMDB != nil else {
            return nil
        }
        if let season, let episode,
           (0...100).contains(season),
           (1...10_000).contains(episode) {
            return TraktIdentity(
                kind: .episode, imdb: validIMDb, tmdb: validTMDB,
                season: season, episode: episode)
        }
        if season != nil || episode != nil { return nil }
        return TraktIdentity(kind: .movie, imdb: validIMDb,
                             tmdb: validTMDB,
                             season: nil, episode: nil)
    }

    /// JSON body fragment for scrobble/history calls.
    var scrobbleBody: [String: Any] {
        switch kind {
        case .movie:
            return ["movie": ["ids": ids]]
        case .episode:
            return [
                "show": ["ids": ids],
                "episode": ["season": season ?? 0,
                            "number": episode ?? 0]
            ]
        }
    }
}

enum TraktError: LocalizedError {
    case missingCredentials
    case notConnected
    case rateLimited
    case http(Int)
    case network(String)
    case deviceCodeExpired
    case deviceCodeDenied
    case keychainWriteFailed
    case malformedRequest

    var errorDescription: String? {
        switch self {
        case .missingCredentials:
            return "أدخل Client ID الخاص بتطبيق Trakt تبعك أولًا — ما تحتاج Client Secret."
        case .notConnected:
            return "Trakt غير مربوط بعد."
        case .rateLimited:
            return "Trakt طلب التمهّل (حد المعدل) — بنعيد المحاولة بعد شوي."
        case .http(let code):
            return "Trakt رجّع خطأ HTTP \(code)."
        case .network(let message):
            return "مشكلة اتصال بـ Trakt: \(message)"
        case .deviceCodeExpired:
            return "انتهت صلاحية رمز الربط — اطلب رمزًا جديدًا."
        case .deviceCodeDenied:
            return "تم رفض ربط Trakt من صفحة التفعيل."
        case .keychainWriteFailed:
            return "تعذر حفظ بيانات Trakt في Keychain على هذا الجهاز، فما اعتبرنا الحساب مرتبطًا."
        case .malformedRequest:
            return "تعذر تجهيز طلب Trakt — ما تم إرسال شيء."
        }
    }
}

@MainActor
final class TraktService: ObservableObject {
    static let shared = TraktService()

    /// Set by AppStore so pulls can merge into local state.
    weak var store: AppStore? {
        didSet { loadLastSyncDate() }
    }

    @Published private(set) var isConnected: Bool
    @Published private(set) var isConnecting = false
    @Published private(set) var isSyncing = false
    /// Device-code shown to the user during connect (trakt.tv/activate).
    @Published private(set) var userCode: String?
    @Published private(set) var verificationURL: String?
    @Published private(set) var lastSyncDate: Date?
    @Published private(set) var lastError: String?
    /// Note about items skipped for lack of IMDb/TMDB ids.
    @Published private(set) var skippedNote: String?

    private var deviceCode: String?
    private var pollTask: Task<Void, Never>?
    private var autoRefreshTask: Task<Void, Never>?
    private var rateLimitedUntil: Date = .distantPast
    private var lastPullAt: Date = .distantPast
    private var skippedUnmapped = 0
    /// Bumped on connect/disconnect: an async operation that
    /// started under the previous account must never merge its
    /// results (or mark items synced) under the new one.
    private var sessionGeneration = 0
    /// Profile that started the in-flight connect flow; sync is
    /// enabled for THAT profile, not whichever is active when
    /// the device-code poll eventually succeeds.
    private var connectingProfileID: String?
    /// Serializes scrobble/history/watchlist/rating mutations
    /// so an add and a later remove (or start/pause/stop) can
    /// never arrive at Trakt out of order.
    private var mutationTask: Task<Void, Never>?
    /// In-flight token refresh, shared by concurrent callers:
    /// parallel refreshes race Trakt's token rotation and the
    /// loser invalidates the winner's tokens.
    private var refreshTask: Task<String, Error>?
    /// A forced pull requested while one was already running
    /// (e.g. return from Infuse) is queued, not dropped.
    private var pendingForcePull = false

    private static let lastSyncKey = "wamda.trakt.lastSync"
    private let baseURL = "https://api.trakt.tv"
    /// OAuth host per current Trakt docs: authorize, token,
    /// refresh, revoke and the device flow all live here.
    private let authBaseURL = "https://auth.trakt.tv"
    /// PKCE verifier for an in-flight authorization-code flow.
    /// Memory only, one sign-in, discarded after exchange.
    private var pkceVerifier: String?

    private init() {
        isConnected = KeychainStore.load(
            KeychainStore.Keys.traktAccessToken) != nil
        lastSyncDate = nil
    }

    /// Last-sync is per profile (sync settings are per profile);
    /// a single global stamp showed one profile's sync time in
    /// another. Legacy global value is the fallback.
    private func loadLastSyncDate() {
        let profileID = store?.activeProfileID
        var stored = 0.0
        if let profileID {
            stored = UserDefaults.standard.double(
                forKey: Self.lastSyncKey + "." + profileID)
        }
        if stored <= 0 {
            stored = UserDefaults.standard.double(
                forKey: Self.lastSyncKey)
        }
        lastSyncDate = stored > 0
            ? Date(timeIntervalSince1970: stored) : nil
    }

    /// AppStore calls this on profile switch so per-profile
    /// sync state (last-sync stamp, pull throttle) follows the
    /// newly active profile instead of leaking across.
    func profileDidSwitch() {
        loadLastSyncDate()
        lastPullAt = .distantPast
    }

    /// Client ID alone is enough (item 17): Trakt deprecated
    /// the secret for user sign-in (PKCE instead), so requiring
    /// it blocked every new app that never received one.
    var hasCredentials: Bool {
        KeychainStore.load(KeychainStore.Keys.traktClientID) != nil
    }

    /// Whether a legacy secret is also stored (optional).
    var hasClientSecret: Bool {
        KeychainStore.load(KeychainStore.Keys.traktClientSecret) != nil
    }

    /// Save the Client ID; the secret is optional legacy. An
    /// empty secret clears any stored one so it stops being
    /// sent — saving ID-only is a deliberate choice.
    @discardableResult
    func saveCredentials(clientID: String,
                         clientSecret: String = "") -> Bool {
        let id = clientID.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let secret = clientSecret.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !id.isEmpty else {
            lastError = TraktError.missingCredentials
                .localizedDescription
            return false
        }
        // Changing the Client ID invalidates tokens issued to
        // the old app: keeping them left a "connected" account
        // whose every call Trakt rejects.
        let previousID = KeychainStore.load(
            KeychainStore.Keys.traktClientID)
        guard KeychainStore.save(
                id, for: KeychainStore.Keys.traktClientID)
        else {
            lastError = TraktError.keychainWriteFailed
                .localizedDescription
            return false
        }
        let secretStored = secret.isEmpty
            ? KeychainStore.delete(
                KeychainStore.Keys.traktClientSecret)
            : KeychainStore.save(
                secret, for: KeychainStore.Keys.traktClientSecret)
        guard secretStored else {
            lastError = TraktError.keychainWriteFailed
                .localizedDescription
            return false
        }
        if let previousID, previousID != id, isConnected {
            disconnect()
        }
        lastError = nil
        return true
    }

    /// False when a token could not actually be removed from
    /// the Keychain — the UI must not claim "disconnected"
    /// while a live token is still stored.
    @discardableResult
    func disconnect() -> Bool {
        sessionGeneration += 1
        pollTask?.cancel()
        pollTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        userCode = nil
        verificationURL = nil
        deviceCode = nil
        connectingProfileID = nil
        isConnecting = false
        let removedAccess = KeychainStore.delete(
            KeychainStore.Keys.traktAccessToken)
        let removedRefresh = KeychainStore.delete(
            KeychainStore.Keys.traktRefreshToken)
        let removedExpiry = KeychainStore.delete(
            KeychainStore.Keys.traktTokenExpiry)
        isConnected = KeychainStore.load(
            KeychainStore.Keys.traktAccessToken) != nil
        let removed = removedAccess && removedRefresh
            && removedExpiry && !isConnected
        if !removed {
            lastError = TraktError.keychainWriteFailed
                .localizedDescription
        }
        return removed
    }

    // MARK: Device-code OAuth

    func beginConnect() async {
        guard let clientID = KeychainStore.load(
            KeychainStore.Keys.traktClientID) else {
            lastError = TraktError.missingCredentials.localizedDescription
            return
        }
        isConnecting = true
        lastError = nil
        connectingProfileID = store?.activeProfileID
        do {
            let (data, status) = try await rawRequest(
                method: "POST", path: "/oauth/device/code",
                body: ["client_id": clientID], authorized: false)
            guard status == 200,
                  let json = try? JSONSerialization.jsonObject(
                    with: data) as? [String: Any],
                  let code = json["device_code"] as? String,
                  let shown = json["user_code"] as? String else {
                throw TraktError.http(status)
            }
            deviceCode = code
            userCode = shown
            verificationURL = (json["verification_url"] as? String)
                ?? "https://auth.trakt.tv/activate"
            let interval = (json["interval"] as? NSNumber)?.doubleValue ?? 5
            let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue
                ?? 600
            pollTask?.cancel()
            pollTask = Task { [weak self] in
                await self?.pollForToken(interval: interval,
                                         expiresIn: expiresIn)
            }
        } catch {
            isConnecting = false
            lastError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    func cancelConnect() {
        pollTask?.cancel()
        pollTask = nil
        isConnecting = false
        userCode = nil
        verificationURL = nil
        deviceCode = nil
        pkceVerifier = nil
    }

    // MARK: PKCE authorization-code flow (item 17)
    //
    // Trakt's recommended sign-in: no client_secret anywhere.
    // A fresh code_verifier (43-128 chars, unreserved set) is
    // generated per sign-in, its SHA-256 base64url digest goes
    // to the authorize URL as code_challenge (S256, the only
    // method Trakt supports), and the verifier itself is sent
    // once at token exchange. The device flow above stays the
    // primary TV path (no browser on tvOS); this is for any
    // surface that can open the authorize page and receive
    // the redirect back.

    /// Build the PKCE authorize URL for the saved Client ID.
    /// Stores the verifier in memory for the exchange; calling
    /// again replaces it (one sign-in at a time).
    func pkceAuthorizeURL(redirectURI: String) -> URL? {
        guard let clientID = KeychainStore.load(
            KeychainStore.Keys.traktClientID) else {
            lastError = TraktError.missingCredentials
                .localizedDescription
            return nil
        }
        let verifier = Self.makeCodeVerifier()
        pkceVerifier = verifier
        var components = URLComponents(
            string: authBaseURL + "/oauth/authorize")
        components?.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge",
                         value: Self.codeChallenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method",
                         value: "S256")
        ]
        return components?.url
    }

    /// Exchange an authorization code for tokens with the
    /// stored PKCE verifier. No client_secret is sent.
    func exchangeAuthorizationCode(_ code: String,
                                   redirectURI: String) async {
        guard let clientID = KeychainStore.load(
            KeychainStore.Keys.traktClientID),
              let verifier = pkceVerifier else {
            lastError = TraktError.missingCredentials
                .localizedDescription
            return
        }
        isConnecting = true
        lastError = nil
        connectingProfileID = store?.activeProfileID
        defer {
            isConnecting = false
            pkceVerifier = nil
        }
        do {
            let (data, status) = try await rawRequest(
                method: "POST", path: "/oauth/token",
                body: ["code": code,
                       "client_id": clientID,
                       "redirect_uri": redirectURI,
                       "grant_type": "authorization_code",
                       "code_verifier": verifier],
                authorized: false)
            guard status == 200 else {
                throw TraktError.http(status)
            }
            try storeTokens(from: data)
            sessionGeneration += 1
            isConnected = true
            enableSyncForConnectingProfile()
            await pullSync(force: true)
        } catch {
            lastError = (error as? LocalizedError)?
                .errorDescription ?? error.localizedDescription
        }
    }

    /// Enable sync on the profile that started connecting —
    /// never on whichever profile happens to be active when
    /// the (possibly minutes-long) device flow completes.
    private func enableSyncForConnectingProfile() {
        guard let store else { return }
        if let profileID = connectingProfileID {
            store.setTraktSyncEnabled(true, profileID: profileID)
        } else {
            store.settings.traktSyncEnabled = true
        }
        connectingProfileID = nil
    }

    /// 64-char verifier from the RFC 7636 unreserved set,
    /// drawn from the system CSPRNG.
    static func makeCodeVerifier() -> String {
        let alphabet = Array(
            "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                + "abcdefghijklmnopqrstuvwxyz"
                + "0123456789-._~")
        var generator = SystemRandomNumberGenerator()
        return String((0..<64).map { _ in
            alphabet[Int.random(in: 0..<alphabet.count,
                                using: &generator)]
        })
    }

    /// S256 challenge: base64url(SHA-256(verifier)), no padding.
    static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func pollForToken(interval: Double, expiresIn: Double) async {
        guard let code = deviceCode,
              let clientID = KeychainStore.load(
                KeychainStore.Keys.traktClientID) else { return }
        // Legacy secret only when the user actually saved one.
        let clientSecret = KeychainStore.load(
            KeychainStore.Keys.traktClientSecret)
        var wait = max(interval, 1)
        let deadline = Date().addingTimeInterval(expiresIn)
        while !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(
                nanoseconds: UInt64(wait * 1_000_000_000))
            if Task.isCancelled { return }
            do {
                var tokenBody: [String: Any] = [
                    "code": code, "client_id": clientID]
                if let clientSecret {
                    tokenBody["client_secret"] = clientSecret
                }
                let (data, status) = try await rawRequest(
                    method: "POST", path: "/oauth/device/token",
                    body: tokenBody,
                    authorized: false, surfaceRateLimit: true)
                switch status {
                case 200:
                    try storeTokens(from: data)
                    sessionGeneration += 1
                    isConnected = true
                    isConnecting = false
                    userCode = nil
                    verificationURL = nil
                    deviceCode = nil
                    enableSyncForConnectingProfile()
                    await pullSync(force: true)
                    return
                case 400:
                    continue            // authorization pending
                case 404, 410:
                    throw TraktError.deviceCodeExpired
                case 418:
                    throw TraktError.deviceCodeDenied
                case 429:
                    wait += 5           // slow down, per Trakt docs
                    continue
                default:
                    throw TraktError.http(status)
                }
            } catch {
                if Task.isCancelled { return }
                isConnecting = false
                userCode = nil
                verificationURL = nil
                deviceCode = nil
                lastError = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                return
            }
        }
        if !Task.isCancelled {
            isConnecting = false
            userCode = nil
            verificationURL = nil
            deviceCode = nil
            lastError = TraktError.deviceCodeExpired.localizedDescription
        }
    }

    private func storeTokens(from data: Data) throws {
        guard let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let access = json["access_token"] as? String else {
            throw TraktError.http(200)
        }
        guard KeychainStore.save(
                access, for: KeychainStore.Keys.traktAccessToken)
        else { throw TraktError.keychainWriteFailed }
        if let refresh = json["refresh_token"] as? String {
            guard KeychainStore.save(
                    refresh,
                    for: KeychainStore.Keys.traktRefreshToken)
            else {
                // Access without its refresh token strands the
                // account at expiry; fail the connect instead
                // of claiming success.
                KeychainStore.delete(
                    KeychainStore.Keys.traktAccessToken)
                throw TraktError.keychainWriteFailed
            }
        }
        let created = (json["created_at"] as? NSNumber)?.doubleValue
            ?? Date().timeIntervalSince1970
        let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue
            ?? 7_776_000
        guard KeychainStore.save(
                String(created + expiresIn),
                for: KeychainStore.Keys.traktTokenExpiry)
        else { throw TraktError.keychainWriteFailed }
    }

    /// Refreshes the access token before expiry (5-minute
    /// margin), or immediately when `force` (a 401 means the
    /// stored token was revoked/rotated elsewhere). Concurrent
    /// callers share ONE refresh: parallel refreshes race
    /// Trakt's token rotation and invalidate each other.
    private func ensureValidToken(force: Bool = false)
        async throws -> String {
        guard let access = KeychainStore.load(
            KeychainStore.Keys.traktAccessToken) else {
            throw TraktError.notConnected
        }
        let expiry = KeychainStore.load(
            KeychainStore.Keys.traktTokenExpiry)
            .flatMap(Double.init) ?? 0
        if !force,
           Date().timeIntervalSince1970 <= expiry - 300 {
            return access
        }
        if let refreshTask {
            return try await refreshTask.value
        }
        let generation = sessionGeneration
        let task = Task<String, Error> { [weak self] in
            guard let self else { throw TraktError.notConnected }
            return try await self.performTokenRefresh(
                generation: generation)
        }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    private func performTokenRefresh(generation: Int)
        async throws -> String {
        guard let access = KeychainStore.load(
            KeychainStore.Keys.traktAccessToken) else {
            throw TraktError.notConnected
        }
        guard let refresh = KeychainStore.load(
            KeychainStore.Keys.traktRefreshToken),
              let clientID = KeychainStore.load(
                KeychainStore.Keys.traktClientID) else {
            if generation == sessionGeneration {
                disconnect()
            }
            throw TraktError.notConnected
        }
        var refreshBody: [String: Any] = [
            "refresh_token": refresh,
            "client_id": clientID,
            "redirect_uri": "urn:ietf:wg:oauth:2.0:oob",
            "grant_type": "refresh_token"]
        if let clientSecret = KeychainStore.load(
            KeychainStore.Keys.traktClientSecret) {
            refreshBody["client_secret"] = clientSecret
        }
        let (data, status) = try await rawRequest(
            method: "POST", path: "/oauth/token",
            body: refreshBody,
            authorized: false)
        guard status == 200 else {
            if status == 401 || status == 400 {
                if generation == sessionGeneration {
                    disconnect()
                }
                throw TraktError.notConnected
            }
            throw TraktError.http(status)
        }
        // The account changed while refreshing: do not store
        // the old account's tokens over the new one's.
        guard generation == sessionGeneration else {
            throw TraktError.notConnected
        }
        try storeTokens(from: data)
        return KeychainStore.load(
            KeychainStore.Keys.traktAccessToken) ?? access
    }

    // MARK: HTTP

    private func rawRequest(method: String, path: String,
                            body: [String: Any]?,
                            authorized: Bool,
                            forceTokenRefresh: Bool = false,
                            surfaceRateLimit: Bool = false)
        async throws -> (Data, Int) {
        if Date() < rateLimitedUntil, !surfaceRateLimit {
            throw TraktError.rateLimited
        }
        // OAuth routes live on the auth host; everything else
        // stays on the API host (current Trakt docs).
        let host = path.hasPrefix("/oauth/")
            ? authBaseURL : baseURL
        guard let url = URL(string: host + path) else {
            throw TraktError.network(path)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2", forHTTPHeaderField: "trakt-api-version")
        if let clientID = KeychainStore.load(
            KeychainStore.Keys.traktClientID) {
            request.setValue(clientID, forHTTPHeaderField: "trakt-api-key")
        }
        if authorized {
            let token = try await ensureValidToken(
                force: forceTokenRefresh)
            request.setValue("Bearer \(token)",
                             forHTTPHeaderField: "Authorization")
        }
        if let body {
            // A body that fails to serialize must fail the
            // call — sending the request bodyless turned
            // deletes/removes into malformed no-ops Trakt
            // answered as if nothing was asked.
            do {
                request.httpBody = try JSONSerialization.data(
                    withJSONObject: body)
            } catch {
                throw TraktError.malformedRequest
            }
        }
        do {
            let (data, response) = try await URLSession.shared.data(
                for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 429 {
                // Respect the rate limit: stop calling Trakt for a
                // while instead of retrying into it.
                let retryAfter = (response as? HTTPURLResponse)?
                    .value(forHTTPHeaderField: "Retry-After")
                    .flatMap(Double.init) ?? 60
                rateLimitedUntil = Date().addingTimeInterval(
                    min(max(retryAfter, 30), 900))
                // The device-code poll needs the 429 itself to
                // apply Trakt's slow-down rule; throwing here
                // made that branch unreachable and killed the
                // connect flow on the first rate limit.
                if surfaceRateLimit { return (data, status) }
                throw TraktError.rateLimited
            }
            return (data, status)
        } catch let error as TraktError {
            throw error
        } catch {
            throw TraktError.network(error.localizedDescription)
        }
    }

    private func authorizedJSON(method: String, path: String,
                                body: [String: Any]? = nil) async throws
        -> Any {
        var (data, status) = try await rawRequest(
            method: method, path: path, body: body, authorized: true)
        if status == 401 {
            // Token revoked/rotated server-side while locally
            // unexpired: force one refresh and retry once
            // instead of failing every sync until expiry.
            (data, status) = try await rawRequest(
                method: method, path: path, body: body,
                authorized: true, forceTokenRefresh: true)
        }
        guard (200..<300).contains(status) else {
            throw TraktError.http(status)
        }
        if data.isEmpty { return [String: Any]() }
        // Watched-history payloads run to megabytes; parsing
        // them on the main actor froze the UI on every pull.
        let payload = data
        return await Task.detached(priority: .userInitiated) {
            (try? JSONSerialization.jsonObject(with: payload))
                ?? [String: Any]()
        }.value
    }

    /// Run a Trakt mutation after all previously queued ones,
    /// preserving call order (add-then-remove, start/pause/
    /// stop) regardless of network timing.
    private func enqueueMutation(
        _ operation: @escaping @MainActor () async -> Void) {
        let previous = mutationTask
        mutationTask = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    // MARK: Scrobbling (internal engines)

    enum ScrobbleAction: String {
        case start, pause, stop
    }

    /// Fire-and-forget scrobble from the player. Callers throttle:
    /// start once, pause checkpoints at most every 60 s, pause/stop on
    /// exit. Progress >= 90% on stop is treated as watched by Trakt;
    /// below that, stop saves playback progress.
    func scrobble(_ action: ScrobbleAction, identity: TraktIdentity?,
                  progressPercent: Double) {
        // Gate on the ORIGINATING profile's settings, captured
        // now — a profile switch before the request lands must
        // not change whose playback gets scrobbled.
        guard let store, isConnected, !store.isGuestMode,
              let settings = store.profileSettings(
                id: store.activeProfileID),
              settings.traktSyncEnabled,
              settings.traktScrobbleEnabled else {
            return
        }
        guard let identity else {
            noteSkipped()
            return
        }
        var body = identity.scrobbleBody
        body["progress"] = min(max(progressPercent, 0), 100)
        body["app_version"] = Bundle.main.infoDictionary?[
            "CFBundleShortVersionString"] as? String ?? "1.0"
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        body["app_date"] = formatter.string(from: Date())
        let generation = sessionGeneration
        enqueueMutation { [weak self] in
            guard let self,
                  generation == self.sessionGeneration else { return }
            do {
                _ = try await self.authorizedJSON(
                    method: "POST",
                    path: "/scrobble/\(action.rawValue)", body: body)
            } catch {
                self.lastError = (error as? LocalizedError)?
                    .errorDescription ?? error.localizedDescription
            }
        }
    }

    /// Push a local watched mark/unmark to Trakt history.
    /// Unmarking uses POST /sync/history/remove — Trakt has no
    /// DELETE-with-body history endpoint, and the old code
    /// never pushed unmarks at all, so the next pull resurrected
    /// every title the user had unmarked.
    func pushWatched(identity: TraktIdentity?,
                     watched: Bool = true) {
        guard let store, isConnected, !store.isGuestMode,
              let settings = store.profileSettings(
                id: store.activeProfileID),
              settings.traktSyncEnabled,
              settings.traktPushWatchedEnabled else {
            return
        }
        guard let identity else {
            noteSkipped()
            return
        }
        let body: [String: Any]
        switch identity.kind {
        case .movie:
            body = ["movies": [["ids": identity.ids]]]
        case .episode:
            body = ["shows": [[
                "ids": identity.ids,
                "seasons": [[
                    "number": identity.season ?? 0,
                    "episodes": [["number": identity.episode ?? 0]]
                ]]
            ]]]
        }
        let path = watched ? "/sync/history" : "/sync/history/remove"
        let generation = sessionGeneration
        enqueueMutation { [weak self] in
            guard let self,
                  generation == self.sessionGeneration else { return }
            do {
                _ = try await self.authorizedJSON(
                    method: "POST", path: path, body: body)
            } catch {
                self.lastError = (error as? LocalizedError)?
                    .errorDescription ?? error.localizedDescription
            }
        }
    }

    private var lastSkippedNoteAt: Date = .distantPast

    private func noteSkipped() {
        // Throttled so scrobble checkpoints for one unmapped title
        // don't inflate the count.
        guard Date().timeIntervalSince(lastSkippedNoteAt) > 60 else {
            return
        }
        lastSkippedNoteAt = Date()
        skippedUnmapped += 1
        skippedNote = "تخطّينا \(skippedUnmapped) عنصر بدون معرّف IMDb/TMDB — المزامنة تعتمد على المعرّفات، ما نخمّن بالاسم."
    }

    // MARK: Automatic background refresh

    /// Starts the automatic refresh loop: pull every 5 minutes while
    /// the app is active. Debounced by pullSync's 1-minute throttle
    /// and rate-limit aware (429 backoff stops calls). No user action
    /// needed once Trakt is connected — sync is fully automatic.
    func startAutoRefresh() {
        guard autoRefreshTask == nil else { return }
        autoRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                if Task.isCancelled { return }
                await self?.pullSync()
            }
        }
    }

    func stopAutoRefresh() {
        autoRefreshTask?.cancel()
        autoRefreshTask = nil
    }

    // MARK: Pull sync (Trakt -> Wamda, incl. Infuse progress)

    /// Pulls playback progress + watched history and merges newest-wins
    /// into the active profile. Automatic triggers: app launch,
    /// scenePhase active, Home appearing, detail page opening, before
    /// internal playback, before Infuse handoff, immediately on
    /// return from Infuse, and every 5 minutes while active.
    /// Throttled to once a minute unless forced (pre-playback,
    /// Infuse return, manual fallback button).
    func pullSync(force: Bool = false) async {
        guard let store, isConnected, !store.isGuestMode else {
            return
        }
        // Capture the originating profile + its settings +
        // account generation. The merge lands in THAT profile
        // even if the user switches mid-pull; the old code
        // merged into whichever profile was active on arrival,
        // leaking one profile's Trakt state into another.
        let profileID = store.activeProfileID
        guard let settings = store.profileSettings(id: profileID)
        else { return }
        guard settings.traktSyncEnabled,
              settings.traktPullEnabled else {
            if force {
                lastError = "فعّل مزامنة Trakt وسحب التقدّم من الخيارات تحت عشان تشتغل المزامنة."
            }
            return
        }
        if isSyncing {
            // A forced pull (Infuse return, manual) during a
            // running pull is queued, not silently dropped.
            if force { pendingForcePull = true }
            return
        }
        if !force, Date().timeIntervalSince(lastPullAt) < 60 {
            return
        }
        isSyncing = true
        let generation = sessionGeneration
        do {
            let playback = try await authorizedJSON(
                method: "GET", path: "/sync/playback")
            let watchedMovies = try await authorizedJSON(
                method: "GET", path: "/sync/watched/movies")
            let watchedShows = try await authorizedJSON(
                method: "GET", path: "/sync/watched/shows")
            guard generation == sessionGeneration else {
                isSyncing = false
                return
            }
            store.applyTraktPull(
                playback: playback as? [[String: Any]] ?? [],
                watchedMovies: watchedMovies as? [[String: Any]] ?? [],
                watchedShows: watchedShows as? [[String: Any]] ?? [],
                profileID: profileID)
            await pullWatchlist(profileID: profileID,
                                generation: generation)
            await pullRatings(profileID: profileID,
                              generation: generation)
            guard generation == sessionGeneration else {
                isSyncing = false
                return
            }
            lastPullAt = Date()
            lastSyncDate = Date()
            let stamp = lastSyncDate?.timeIntervalSince1970 ?? 0
            UserDefaults.standard.set(
                stamp, forKey: Self.lastSyncKey + "." + profileID)
            UserDefaults.standard.set(
                stamp, forKey: Self.lastSyncKey)
            lastError = nil
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isSyncing = false
        if pendingForcePull {
            pendingForcePull = false
            await pullSync(force: true)
        }
    }
}

// MARK: - Watchlist, calendar, recommendations, stats

/// A title-level Trakt identity (movie or show) for watchlist calls.
struct TraktTitleIdentity {
    var isShow: Bool
    var ids: [String: Any]
    var localMetaID: String

    static func parse(metaID: String, type: String)
        -> TraktTitleIdentity? {
        // An episode id passed where a title id belongs
        // (tt…:1:2 / tmdb:…:1:2) still identifies its show:
        // strip valid trailing coordinates instead of failing
        // the whole watchlist/rating push as "unmapped".
        var id = metaID.trimmingCharacters(in: .whitespaces)
        let parts = id.split(separator: ":").map(String.init)
        if parts.count >= 3,
           let season = Int(parts[parts.count - 2]),
           let episode = Int(parts[parts.count - 1]),
           (0...100).contains(season),
           (1...10_000).contains(episode) {
            id = parts.dropLast(2).joined(separator: ":")
        }
        if let imdb = TraktIdentity.normalizedIMDb(id) {
            return TraktTitleIdentity(
                isShow: type == "series",
                ids: ["imdb": imdb], localMetaID: imdb)
        }
        if let tmdb = TraktIdentity.normalizedTMDB(id) {
            return TraktTitleIdentity(
                isShow: type == "series",
                ids: ["tmdb": tmdb],
                localMetaID: "tmdb:\(tmdb)")
        }
        return nil
    }

    var watchlistBody: [String: Any] {
        isShow ? ["shows": [["ids": ids]]]
               : ["movies": [["ids": ids]]]
    }
}

struct TraktRecommendation: Identifiable, Hashable {
    var metaID: String
    var type: String          // movie / series
    var name: String
    var year: Int?
    var overview: String?
    var genres: [String] = []
    var runtimeMinutes: Int?
    var id: String { type + "|" + metaID }
}

struct TraktCalendarEntry: Identifiable, Hashable {
    var metaID: String
    var type: String
    var showName: String
    var episodeLabel: String
    var airDate: Date
    var id: String { metaID + "|" + episodeLabel + "|\(airDate.timeIntervalSince1970)" }
}

struct TraktStatsSummary {
    var moviesWatched: Int = 0
    var movieMinutes: Int = 0
    var episodesWatched: Int = 0
    var episodeMinutes: Int = 0
    var showsWatched: Int = 0
}

extension TraktService {
    private func watchlistSyncAllowed(profileID: String) -> Bool {
        guard let store, isConnected, !store.isGuestMode,
              let settings = store.profileSettings(id: profileID)
        else { return false }
        return settings.traktSyncEnabled
            && settings.traktWatchlistEnabled
    }

    /// Push one watchlist add/remove immediately (automatic
    /// sync). Removal is POST /sync/watchlist/remove — Trakt
    /// has no DELETE /sync/watchlist, and a DELETE carrying a
    /// JSON body is dropped/mangled by intermediaries, which
    /// is why removals never reached Trakt and the next pull
    /// resurrected them.
    func pushWatchlistChange(metaID: String, type: String,
                             added: Bool,
                             profileID: String? = nil) {
        guard let store else { return }
        let profileID = profileID ?? store.activeProfileID
        guard watchlistSyncAllowed(profileID: profileID) else {
            return
        }
        guard let identity = TraktTitleIdentity.parse(
            metaID: metaID, type: type) else {
            noteSkipped()
            return
        }
        let path = added
            ? "/sync/watchlist" : "/sync/watchlist/remove"
        let generation = sessionGeneration
        enqueueMutation { [weak self] in
            guard let self,
                  generation == self.sessionGeneration else { return }
            do {
                _ = try await self.authorizedJSON(
                    method: "POST", path: path,
                    body: identity.watchlistBody)
                self.store?.markWatchlistSynced(
                    metaID: identity.localMetaID, synced: added,
                    profileID: profileID)
            } catch {
                self.lastError = (error as? LocalizedError)?
                    .errorDescription ?? error.localizedDescription
            }
        }
    }

    /// Pull the Trakt watchlist and merge both ways. Called from
    /// pullSync so it rides the same automatic triggers.
    func pullWatchlist(profileID: String? = nil,
                       generation: Int? = nil) async {
        guard let store else { return }
        let profileID = profileID ?? store.activeProfileID
        let generation = generation ?? sessionGeneration
        guard watchlistSyncAllowed(profileID: profileID) else {
            return
        }
        do {
            let movies = try await authorizedJSON(
                method: "GET", path: "/sync/watchlist/movies")
            let shows = try await authorizedJSON(
                method: "GET", path: "/sync/watchlist/shows")
            var remote: [MediaCollection.Item] = []
            var aliases: [String: [String]] = [:]
            for entry in movies as? [[String: Any]] ?? [] {
                if let item = Self.watchlistItem(
                    entry["movie"] as? [String: Any], type: "movie") {
                    remote.append(item)
                    if let ids = (entry["movie"]
                            as? [String: Any])?["ids"]
                            as? [String: Any] {
                        aliases[item.metaID] = Self.allMetaIDs(
                            fromIDs: ids)
                    }
                }
            }
            for entry in shows as? [[String: Any]] ?? [] {
                if let item = Self.watchlistItem(
                    entry["show"] as? [String: Any], type: "series") {
                    remote.append(item)
                    if let ids = (entry["show"]
                            as? [String: Any])?["ids"]
                            as? [String: Any] {
                        aliases[item.metaID] = Self.allMetaIDs(
                            fromIDs: ids)
                    }
                }
            }
            guard generation == sessionGeneration else { return }
            let unsyncedLocal = store.applyTraktWatchlist(
                remote: remote, aliases: aliases,
                profileID: profileID)
            // Local additions Trakt has not seen yet go up now,
            // still attributed to the originating profile.
            for item in unsyncedLocal {
                pushWatchlistChange(metaID: item.metaID,
                                    type: item.type, added: true,
                                    profileID: profileID)
            }
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    private static func watchlistItem(_ object: [String: Any]?,
                                      type: String)
        -> MediaCollection.Item? {
        guard let object,
              let ids = object["ids"] as? [String: Any] else { return nil }
        let metaID: String
        if let rawIMDb = ids["imdb"] as? String,
           let imdb = TraktIdentity.normalizedIMDb(rawIMDb) {
            metaID = imdb
        } else if let tmdb = (ids["tmdb"] as? NSNumber)?.intValue,
                  tmdb > 0 {
            metaID = "tmdb:\(tmdb)"
        } else {
            return nil
        }
        return MediaCollection.Item(
            metaID: metaID, type: type,
            name: object["title"] as? String ?? metaID, poster: nil)
    }

    /// Upcoming episodes/movies from the user's Trakt calendar
    /// (next `days` days). Empty when not connected.
    func fetchCalendar(days: Int = 14) async -> [TraktCalendarEntry] {
        guard isConnected else { return [] }
        let days = min(max(days, 1), 33)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let start = formatter.string(from: Date())
        var entries: [TraktCalendarEntry] = []
        do {
            let shows = try await authorizedJSON(
                method: "GET",
                path: "/calendars/my/shows/\(start)/\(days)?extended=full")
            for entry in shows as? [[String: Any]] ?? [] {
                guard let show = entry["show"] as? [String: Any],
                      let ids = show["ids"] as? [String: Any],
                      let metaID = Self.metaID(fromIDs: ids),
                      let airDate = Self.parseDate(
                        entry["first_aired"] as? String)
                else { continue }
                let episode = entry["episode"] as? [String: Any] ?? [:]
                let season = (episode["season"] as? NSNumber)?.intValue
                let number = (episode["number"] as? NSNumber)?.intValue
                var label = episode["title"] as? String ?? ""
                if let season, let number {
                    label = "S\(season) E\(number)"
                        + (label.isEmpty ? "" : " — \(label)")
                }
                entries.append(TraktCalendarEntry(
                    metaID: metaID, type: "series",
                    showName: show["title"] as? String ?? metaID,
                    episodeLabel: label, airDate: airDate))
            }
            let movies = try await authorizedJSON(
                method: "GET",
                path: "/calendars/my/movies/\(start)/\(days)?extended=full")
            for entry in movies as? [[String: Any]] ?? [] {
                guard let movie = entry["movie"] as? [String: Any],
                      let ids = movie["ids"] as? [String: Any],
                      let metaID = Self.metaID(fromIDs: ids),
                      let airDate = Self.parseDate(
                        entry["release_date"] as? String)
                else { continue }
                entries.append(TraktCalendarEntry(
                    metaID: metaID, type: "movie",
                    showName: movie["title"] as? String ?? metaID,
                    episodeLabel: "", airDate: airDate))
            }
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        return entries.sorted { $0.airDate < $1.airDate }
    }

    /// Trakt recommendations (movies + shows). Posters are not part of
    /// the Trakt payload; the UI resolves them via add-on meta lookup.
    func fetchRecommendations(limit: Int = 20)
        async -> [TraktRecommendation] {
        guard isConnected else { return [] }
        let limit = min(max(limit, 1), 100)
        var result: [TraktRecommendation] = []
        do {
            let movies = try await authorizedJSON(
                method: "GET",
                path: "/recommendations/movies?limit=\(limit)"
                    + "&ignore_collected=false&extended=full")
            for object in movies as? [[String: Any]] ?? [] {
                if let rec = Self.recommendation(object, type: "movie") {
                    result.append(rec)
                }
            }
            let shows = try await authorizedJSON(
                method: "GET",
                path: "/recommendations/shows?limit=\(limit)"
                    + "&ignore_collected=false&extended=full")
            for object in shows as? [[String: Any]] ?? [] {
                if let rec = Self.recommendation(object, type: "series") {
                    result.append(rec)
                }
            }
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        return result
    }

    private static func recommendation(_ object: [String: Any],
                                       type: String)
        -> TraktRecommendation? {
        guard let ids = object["ids"] as? [String: Any],
              let metaID = metaID(fromIDs: ids) else { return nil }
        return TraktRecommendation(
            metaID: metaID,
            type: type,
            name: object["title"] as? String ?? metaID,
            year: (object["year"] as? NSNumber)?.intValue,
            overview: object["overview"] as? String,
            genres: object["genres"] as? [String] ?? [],
            runtimeMinutes: (object["runtime"] as? NSNumber)?.intValue)
    }

    /// Lifetime Trakt stats for the signed-in user.
    func fetchStats() async -> TraktStatsSummary? {
        guard isConnected else { return nil }
        do {
            let json = try await authorizedJSON(
                method: "GET", path: "/users/me/stats")
            guard let dict = json as? [String: Any] else { return nil }
            func section(_ name: String) -> [String: Any] {
                dict[name] as? [String: Any] ?? [:]
            }
            func int(_ dict: [String: Any], _ key: String) -> Int {
                (dict[key] as? NSNumber)?.intValue ?? 0
            }
            return TraktStatsSummary(
                moviesWatched: int(section("movies"), "watched"),
                movieMinutes: int(section("movies"), "minutes"),
                episodesWatched: int(section("episodes"), "watched"),
                episodeMinutes: int(section("episodes"), "minutes"),
                showsWatched: int(section("shows"), "watched"))
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            return nil
        }
    }

    /// All local spellings (tt… and tmdb:…) of a Trakt ids
    /// object, canonical first.
    private static func allMetaIDs(fromIDs ids: [String: Any])
        -> [String] {
        var result: [String] = []
        if let rawIMDb = ids["imdb"] as? String,
           let imdb = TraktIdentity.normalizedIMDb(rawIMDb) {
            result.append(imdb)
        }
        if let tmdb = (ids["tmdb"] as? NSNumber)?.intValue,
           tmdb > 0 {
            result.append("tmdb:\(tmdb)")
        }
        return result
    }

    private static func metaID(fromIDs ids: [String: Any]) -> String? {
        if let rawIMDb = ids["imdb"] as? String,
           let imdb = TraktIdentity.normalizedIMDb(rawIMDb) {
            return imdb
        }
        if let tmdb = (ids["tmdb"] as? NSNumber)?.intValue,
           tmdb > 0 {
            return "tmdb:\(tmdb)"
        }
        return nil
    }

    private static func parseDate(_ text: String?) -> Date? {
        guard let text else { return nil }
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
}

extension TraktService {
    /// Community rating percent (0-100) from
    /// /movies|shows/{id}/ratings. Nil when unmapped/unconnected.
    func fetchCommunityRating(metaID: String, type: String) async
        -> Double? {
        guard isConnected,
              let identity = TraktTitleIdentity.parse(
                metaID: metaID, type: type) else { return nil }
        let slug: String
        if let imdb = identity.ids["imdb"] as? String {
            slug = imdb
        } else if let tmdb = identity.ids["tmdb"] as? Int {
            slug = String(tmdb)
        } else { return nil }
        let path = identity.isShow
            ? "/shows/\(slug)/ratings" : "/movies/\(slug)/ratings"
        guard let json = try? await authorizedJSON(
                method: "GET", path: path),
              let dict = json as? [String: Any],
              let rating = (dict["rating"] as? NSNumber)?.doubleValue,
              rating > 0 else { return nil }
        // Trakt rating is 0-10; display as percent.
        return rating * 10
    }
}


// MARK: - Personal star ratings (/sync/ratings)

extension TraktService {
    /// Push one personal rating (1-5 stars -> Trakt 2-10) or delete
    /// it when stars is nil. Unmapped ids stay local-only.
    func pushPersonalRating(metaID: String, type: String,
                            stars: Int?,
                            profileID: String? = nil) {
        guard let store, isConnected, !store.isGuestMode,
              let settings = store.profileSettings(
                id: profileID ?? store.activeProfileID),
              settings.traktSyncEnabled else { return }
        guard let identity = TraktTitleIdentity.parse(
            metaID: metaID, type: type) else {
            noteSkipped()
            return
        }
        var entry: [String: Any] = ["ids": identity.ids]
        if let stars { entry["rating"] = min(max(stars, 1), 5) * 2 }
        let body: [String: Any] = identity.isShow
            ? ["shows": [entry]] : ["movies": [entry]]
        // Clearing a rating is POST /sync/ratings/remove;
        // DELETE /sync/ratings with a body is not a Trakt
        // endpoint and the rating silently survived.
        let path = stars == nil
            ? "/sync/ratings/remove" : "/sync/ratings"
        let generation = sessionGeneration
        enqueueMutation { [weak self] in
            guard let self,
                  generation == self.sessionGeneration else { return }
            do {
                _ = try await self.authorizedJSON(
                    method: "POST", path: path, body: body)
            } catch {
                self.lastError = (error as? LocalizedError)?
                    .errorDescription ?? error.localizedDescription
            }
        }
    }

    /// Pull personal ratings; remote wins for known titles, local-
    /// only ratings are pushed up (with type from local collections;
    /// unknown-type ratings stay local until the title is opened).
    func pullRatings(profileID: String? = nil,
                     generation: Int? = nil) async {
        guard let store, isConnected, !store.isGuestMode else {
            return
        }
        let profileID = profileID ?? store.activeProfileID
        let generation = generation ?? sessionGeneration
        do {
            var remote: [(metaID: String, type: String,
                          stars: Int, aliases: [String])] = []
            for (path, type) in [
                ("/sync/ratings/movies", "movie"),
                ("/sync/ratings/shows", "series")] {
                let raw = try await authorizedJSON(
                    method: "GET", path: path)
                for entry in raw as? [[String: Any]] ?? [] {
                    guard let rating = (entry["rating"] as? NSNumber)?
                            .intValue, (1...10).contains(rating)
                    else { continue }
                    let node = (entry["movie"] as? [String: Any])
                        ?? (entry["show"] as? [String: Any])
                    guard let ids = node?["ids"] as? [String: Any]
                    else { continue }
                    let spellings = Self.allMetaIDs(fromIDs: ids)
                    guard let metaID = spellings.first else {
                        continue
                    }
                    remote.append((
                        metaID: metaID, type: type,
                        stars: min(max((rating + 1) / 2, 1), 5),
                        aliases: Array(spellings.dropFirst())))
                }
            }
            guard generation == sessionGeneration else { return }
            let localOnly = store.applyTraktRatings(
                remote: remote, profileID: profileID)
            for (metaID, stars) in localOnly {
                guard let type = store.knownType(
                        metaID: metaID, profileID: profileID)
                else { continue }
                pushPersonalRating(metaID: metaID, type: type,
                                   stars: stars,
                                   profileID: profileID)
            }
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
    }
}
