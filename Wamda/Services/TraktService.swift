import Combine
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
              let value = Int(digits),
              (1...999_999_999).contains(value) else { return nil }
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
        let validTMDB = tmdb.flatMap {
            (1...999_999_999).contains($0) ? $0 : nil
        }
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
    /// A 2xx response whose body is not the JSON shape the
    /// endpoint promises. Treating it as "empty" once made a
    /// malformed watchlist response delete every synced item.
    case malformedResponse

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
        case .malformedResponse:
            return "رد Trakt بصيغة غير مفهومة — ما غيّرنا شيء وبنعيد المحاولة."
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
    /// Bumped on every connect attempt/cancel: a stale
    /// device-code poll from a cancelled or superseded
    /// attempt must never store tokens.
    private var connectGeneration = 0
    private var outboxDraining = false

    private static let lastSyncKey = "wamda.trakt.lastSync"
    private let baseURL = "https://api.trakt.tv"
    /// OAuth host per current Trakt docs: authorize, token,
    /// refresh, revoke and the device flow all live here.
    private let authBaseURL = "https://auth.trakt.tv"
    /// PKCE verifier for an in-flight authorization-code flow.
    /// Memory only, one sign-in, discarded after exchange.
    private var pkceVerifier: String?
    private var pkceState: String?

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
        guard id.count <= 512, secret.count <= 512 else {
            lastError = TraktError.missingCredentials
                .localizedDescription
            return false
        }
        let previousSecret = KeychainStore.load(
            KeychainStore.Keys.traktClientSecret)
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
            // Roll the ID back: a new ID paired with the old
            // secret (or a deleted one) is a broken credential
            // set that looks saved.
            if let previousID {
                KeychainStore.save(
                    previousID,
                    for: KeychainStore.Keys.traktClientID)
            } else {
                KeychainStore.delete(
                    KeychainStore.Keys.traktClientID)
            }
            if let previousSecret {
                KeychainStore.save(
                    previousSecret,
                    for: KeychainStore.Keys.traktClientSecret)
            }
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
        // Capture the token for server-side revocation before
        // deleting it locally; a disconnected-but-not-revoked
        // token stays valid on Trakt until expiry.
        let tokenToRevoke = KeychainStore.load(
            KeychainStore.Keys.traktAccessToken)
        let clientID = KeychainStore.load(
            KeychainStore.Keys.traktClientID)
        sessionGeneration += 1
        connectGeneration += 1
        clearOutbox()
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
        if let tokenToRevoke, let clientID {
            Task { [weak self] in
                await self?.revokeToken(tokenToRevoke,
                                        clientID: clientID)
            }
        }
        return removed
    }

    /// Best-effort POST /oauth/revoke on the auth host.
    private func revokeToken(_ token: String,
                             clientID: String) async {
        var body: [String: Any] = [
            "token": token, "client_id": clientID]
        if let secret = KeychainStore.load(
            KeychainStore.Keys.traktClientSecret) {
            body["client_secret"] = secret
        }
        _ = try? await rawRequest(
            method: "POST", path: "/oauth/revoke", body: body,
            authorized: false)
    }

    // MARK: Device-code OAuth

    func beginConnect() async {
        // Double-link guard: a second tap (or a tap while
        // already connected) must not start a competing
        // device flow whose poll races the first.
        guard !isConnecting, !isConnected else { return }
        guard let clientID = KeychainStore.load(
            KeychainStore.Keys.traktClientID) else {
            lastError = TraktError.missingCredentials.localizedDescription
            return
        }
        connectGeneration += 1
        let attempt = connectGeneration
        isConnecting = true
        lastError = nil
        connectingProfileID = store?.activeProfileID
        do {
            let (data, status) = try await rawRequest(
                method: "POST", path: "/oauth/device/code",
                body: ["client_id": clientID], authorized: false)
            guard attempt == connectGeneration else { return }
            guard status == 200,
                  let json = try? JSONSerialization.jsonObject(
                    with: data) as? [String: Any],
                  let code = json["device_code"] as? String,
                  !code.isEmpty, code.count <= 512,
                  let shown = json["user_code"] as? String,
                  !shown.isEmpty, shown.count <= 64 else {
                throw TraktError.http(status)
            }
            deviceCode = code
            userCode = shown
            // Only ever show a Trakt activation URL, whatever
            // the response claims.
            let claimedURL = json["verification_url"] as? String
            verificationURL = Self.validatedActivationURL(claimedURL)
                ?? "https://auth.trakt.tv/activate"
            // Clamp server-supplied timing: absurd values
            // overflowed the sleep conversion / polled forever.
            let rawInterval = (json["interval"] as? NSNumber)?
                .doubleValue ?? 5
            let interval = rawInterval.isFinite
                ? min(max(rawInterval, 1), 60) : 5
            let rawExpires = (json["expires_in"] as? NSNumber)?
                .doubleValue ?? 600
            let expiresIn = rawExpires.isFinite
                ? min(max(rawExpires, 30), 3_600) : 600
            pollTask?.cancel()
            pollTask = Task { [weak self] in
                await self?.pollForToken(
                    interval: interval, expiresIn: expiresIn,
                    attempt: attempt)
            }
        } catch {
            isConnecting = false
            lastError = (error as? LocalizedError)?.errorDescription
                ?? SecretRedactor.scrub(error.localizedDescription)
        }
    }

    private static func validatedActivationURL(
        _ raw: String?) -> String? {
        guard let raw,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(),
              host == "trakt.tv" || host.hasSuffix(".trakt.tv")
        else { return nil }
        return raw
    }

    func cancelConnect() {
        connectGeneration += 1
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
        guard !isConnecting, !isConnected else { return nil }
        let verifier = Self.makeCodeVerifier()
        pkceVerifier = verifier
        let state = Self.makeCodeVerifier()
        pkceState = state
        var components = URLComponents(
            string: authBaseURL + "/oauth/authorize")
        components?.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge",
                         value: Self.codeChallenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method",
                         value: "S256"),
            URLQueryItem(name: "state", value: state)
        ]
        return components?.url
    }

    /// Exchange an authorization code for tokens with the
    /// stored PKCE verifier. No client_secret is sent.
    func exchangeAuthorizationCode(_ code: String,
                                   redirectURI: String,
                                   state: String? = nil) async {
        // CSRF: when the redirect carries a state, it must be
        // the one this sign-in generated.
        if let state, state != pkceState {
            lastError = TraktError.malformedResponse
                .localizedDescription
            return
        }
        guard !isConnecting, !isConnected,
              !code.isEmpty, code.count <= 2_048 else { return }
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
            pkceState = nil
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
                .errorDescription
                ?? SecretRedactor.scrub(error.localizedDescription)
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

    private func pollForToken(interval: Double, expiresIn: Double,
                              attempt: Int) async {
        guard let code = deviceCode,
              let clientID = KeychainStore.load(
                KeychainStore.Keys.traktClientID) else { return }
        // Legacy secret only when the user actually saved one.
        let clientSecret = KeychainStore.load(
            KeychainStore.Keys.traktClientSecret)
        var wait = max(interval, 1)
        let deadline = Date().addingTimeInterval(expiresIn)
        while !Task.isCancelled, attempt == connectGeneration,
              Date() < deadline {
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
                    guard attempt == connectGeneration else {
                        return
                    }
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
                    wait = min(wait + 5, 60)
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
                    ?? SecretRedactor.scrub(
                        error.localizedDescription)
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

    /// Atomic-ish token swap: the previous trio is captured
    /// and restored on any failure, so a half-written pair
    /// (new access + old refresh, which Trakt rejects and
    /// which strands the account) can never persist.
    private func storeTokens(from data: Data) throws {
        guard let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let access = json["access_token"] as? String,
              !access.isEmpty, access.count <= 4_096 else {
            throw TraktError.malformedResponse
        }
        let refresh = json["refresh_token"] as? String
        if let refresh,
           refresh.isEmpty || refresh.count > 4_096 {
            throw TraktError.malformedResponse
        }
        let now = Date().timeIntervalSince1970
        let rawCreated = (json["created_at"] as? NSNumber)?
            .doubleValue ?? now
        // Sanity-clamp timestamps: absurd created_at /
        // expires_in overflowed into an infinite expiry.
        let created = rawCreated.isFinite
            && rawCreated > now - 86_400
            && rawCreated < now + 3_600 ? rawCreated : now
        let rawExpires = (json["expires_in"] as? NSNumber)?
            .doubleValue ?? 7_776_000
        let expiresIn = rawExpires.isFinite
            ? min(max(rawExpires, 60), 31_536_000) : 7_776_000
        let expiry = String(created + expiresIn)

        let previousAccess = KeychainStore.load(
            KeychainStore.Keys.traktAccessToken)
        let previousRefresh = KeychainStore.load(
            KeychainStore.Keys.traktRefreshToken)
        let previousExpiry = KeychainStore.load(
            KeychainStore.Keys.traktTokenExpiry)
        func rollback() {
            for (value, key) in [
                (previousAccess, KeychainStore.Keys.traktAccessToken),
                (previousRefresh, KeychainStore.Keys.traktRefreshToken),
                (previousExpiry, KeychainStore.Keys.traktTokenExpiry)
            ] {
                if let value {
                    KeychainStore.save(value, for: key)
                } else {
                    KeychainStore.delete(key)
                }
            }
        }
        // Refresh first, then expiry, access last: `isConnected`
        // keys off the access token, so it flips only when
        // the whole trio is in place.
        if let refresh {
            guard KeychainStore.save(
                    refresh,
                    for: KeychainStore.Keys.traktRefreshToken)
            else {
                rollback()
                throw TraktError.keychainWriteFailed
            }
        }
        guard KeychainStore.save(
                expiry, for: KeychainStore.Keys.traktTokenExpiry),
              KeychainStore.save(
                access, for: KeychainStore.Keys.traktAccessToken)
        else {
            rollback()
            throw TraktError.keychainWriteFailed
        }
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
            // Bounded: watched-history is megabytes, not
            // gigabytes; a hostile/broken endpoint must not
            // exhaust memory. Ephemeral session also keeps
            // authorized responses out of any shared cache.
            let (data, response) = try await BoundedHTTP.data(
                for: request, limit: 32_000_000)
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
        } catch BoundedHTTP.Failure.tooLarge {
            throw TraktError.malformedResponse
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TraktError.network(SecretRedactor.scrub(
                error.localizedDescription))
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
        // A body that does not parse is an ERROR, never an
        // empty result: empty watchlist/playback payloads are
        // merged as "everything was removed remotely".
        let payload = data
        let parsed: Any? = await Task.detached(
            priority: .userInitiated) {
            try? JSONSerialization.jsonObject(with: payload)
        }.value
        guard let parsed else {
            throw TraktError.malformedResponse
        }
        return parsed
    }

    /// Confirm a mutation actually landed. Remove endpoints
    /// answer with deleted/not_found counts; a response
    /// claiming neither (and not empty) did not confirm the
    /// delete, so the outbox entry is kept for retry instead
    /// of being dropped as done.
    private func confirmMutation(path: String,
                                 response: Any) throws {
        guard path.hasSuffix("/remove") else { return }
        guard let dict = response as? [String: Any] else {
            throw TraktError.malformedResponse
        }
        if dict.isEmpty { return }
        func total(_ key: String) -> Int? {
            guard let section = dict[key] as? [String: Any]
            else { return nil }
            return section.values.reduce(0) { sum, value in
                if let number = value as? NSNumber {
                    return sum + number.intValue
                }
                if let nested = value as? [String: Any] {
                    return sum + nested.values.reduce(0) {
                        $0 + (($1 as? NSNumber)?.intValue ?? 0)
                    }
                }
                if let array = value as? [Any] {
                    return sum + array.count
                }
                return sum
            }
        }
        let deleted = total("deleted")
        let notFound = total("not_found")
        if deleted == nil, notFound == nil {
            // Some remove responses use a different envelope;
            // only an explicit error shape is a failure.
            if dict["error"] != nil {
                throw TraktError.malformedResponse
            }
            return
        }
        if (deleted ?? 0) + (notFound ?? 0) == 0 {
            throw TraktError.malformedResponse
        }
    }

    // MARK: Persistent mutation outbox
    //
    // Scrobble/history/watchlist/rating pushes used to be
    // fire-and-forget: offline, rate-limited, or killed-app
    // pushes were simply lost (an unmark that never landed
    // resurrected on the next pull). Mutations now persist
    // to a bounded outbox first, drain in order, and are
    // removed only after Trakt confirms. Bodies contain ids
    // and ratings only — never credentials. The outbox is
    // cleared on disconnect so one account's queued pushes
    // never land on the next account.

    private struct OutboxEntry: Codable {
        var id: String
        var path: String
        var bodyJSON: String
        var profileID: String
        var watchlistMetaID: String?
        var watchlistAdded: Bool?
        var createdAt: Double
        var attempts: Int
        /// Scrobble start/pause checkpoints may be evicted
        /// under pressure; deletes/history/rating may not.
        var droppable: Bool
    }

    private static let outboxKey = "wamda.trakt.outbox"
    private static let outboxLimit = 200

    private func loadOutbox() -> [OutboxEntry] {
        guard let data = UserDefaults.standard.data(
                forKey: Self.outboxKey),
              data.count <= 512_000,
              let entries = try? JSONDecoder().decode(
                [OutboxEntry].self, from: data)
        else { return [] }
        return Array(entries.prefix(Self.outboxLimit))
    }

    private func saveOutbox(_ entries: [OutboxEntry]) {
        if entries.isEmpty {
            UserDefaults.standard.removeObject(
                forKey: Self.outboxKey)
            return
        }
        if let data = try? JSONEncoder().encode(
                Array(entries.prefix(Self.outboxLimit))),
           data.count <= 512_000 {
            UserDefaults.standard.set(data, forKey: Self.outboxKey)
        }
    }

    private func clearOutbox() {
        UserDefaults.standard.removeObject(forKey: Self.outboxKey)
    }

    private func enqueueTraktMutation(
        path: String, body: [String: Any], profileID: String,
        watchlistMetaID: String? = nil,
        watchlistAdded: Bool? = nil,
        droppable: Bool = false) {
        guard let bodyData = try? JSONSerialization.data(
                withJSONObject: body),
              let bodyJSON = String(data: bodyData,
                                    encoding: .utf8),
              bodyJSON.count <= 8_192 else {
            lastError = TraktError.malformedRequest
                .localizedDescription
            return
        }
        var entries = loadOutbox()
        // Collapse superseded droppable checkpoints for the
        // same path+body identity is unsafe (progress moves),
        // so only bound the queue: evict oldest droppable
        // first, then oldest overall for non-droppable.
        while entries.count >= Self.outboxLimit {
            if let index = entries.firstIndex(
                where: { $0.droppable }) {
                entries.remove(at: index)
            } else if droppable {
                return
            } else {
                entries.removeFirst()
            }
        }
        entries.append(OutboxEntry(
            id: UUID().uuidString, path: path,
            bodyJSON: bodyJSON, profileID: profileID,
            watchlistMetaID: watchlistMetaID,
            watchlistAdded: watchlistAdded,
            createdAt: Date().timeIntervalSince1970,
            attempts: 0, droppable: droppable))
        saveOutbox(entries)
        drainOutbox()
    }

    /// Drain queued mutations in order. Stops at the first
    /// failure (order preserved) and retries on the next
    /// pull/connect/auto-refresh tick.
    func drainOutbox() {
        guard isConnected, !outboxDraining else { return }
        outboxDraining = true
        let generation = sessionGeneration
        mutationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.outboxDraining = false }
            while generation == self.sessionGeneration {
                var entries = self.loadOutbox()
                guard let entry = entries.first else { return }
                guard let body = (try? JSONSerialization
                        .jsonObject(with: Data(
                            entry.bodyJSON.utf8)))
                        as? [String: Any] else {
                    entries.removeFirst()
                    self.saveOutbox(entries)
                    continue
                }
                do {
                    let response = try await self.authorizedJSON(
                        method: "POST", path: entry.path,
                        body: body)
                    try self.confirmMutation(
                        path: entry.path, response: response)
                    guard generation == self.sessionGeneration
                    else { return }
                    entries = self.loadOutbox()
                    entries.removeAll { $0.id == entry.id }
                    self.saveOutbox(entries)
                    if let metaID = entry.watchlistMetaID,
                       let added = entry.watchlistAdded {
                        self.store?.markWatchlistSynced(
                            metaID: metaID, synced: added,
                            profileID: entry.profileID)
                    }
                } catch {
                    guard generation == self.sessionGeneration
                    else { return }
                    self.lastError = (error as? LocalizedError)?
                        .errorDescription
                        ?? SecretRedactor.scrub(
                            error.localizedDescription)
                    entries = self.loadOutbox()
                    if let index = entries.firstIndex(
                        where: { $0.id == entry.id }) {
                        entries[index].attempts += 1
                        // Poison entries (persistent 4xx /
                        // unconfirmable deletes) must not
                        // block every later mutation forever.
                        let poison: Bool
                        if case TraktError.http(let code) = error {
                            poison = (400...499).contains(code)
                                && code != 401 && code != 429
                        } else if case TraktError
                            .malformedResponse = error {
                            poison = entries[index].attempts >= 5
                        } else {
                            poison = false
                        }
                        if poison
                            || entries[index].attempts >= 20 {
                            entries.remove(at: index)
                            self.saveOutbox(entries)
                            continue
                        }
                    }
                    self.saveOutbox(entries)
                    return
                }
            }
        }
    }

    /// Kids isolation: the Trakt account belongs to the
    /// adult; a kids profile neither pushes to nor pulls
    /// from it.
    private func isKidsProfile(_ profileID: String) -> Bool {
        store?.profiles.first { $0.id == profileID }?
            .isKidsProfile ?? false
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
              !isKidsProfile(store.activeProfileID),
              progressPercent.isFinite,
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
        enqueueTraktMutation(
            path: "/scrobble/\(action.rawValue)", body: body,
            profileID: store.activeProfileID,
            droppable: action != .stop)
    }

    /// Push a local watched mark/unmark to Trakt history.
    /// Unmarking uses POST /sync/history/remove — Trakt has no
    /// DELETE-with-body history endpoint, and the old code
    /// never pushed unmarks at all, so the next pull resurrected
    /// every title the user had unmarked.
    func pushWatched(identity: TraktIdentity?,
                     watched: Bool = true) {
        guard let store, isConnected, !store.isGuestMode,
              !isKidsProfile(store.activeProfileID),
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
        enqueueTraktMutation(
            path: path, body: body,
            profileID: store.activeProfileID)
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
                self?.drainOutbox()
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
        guard !isKidsProfile(profileID),
              let settings = store.profileSettings(id: profileID)
        else { return }
        drainOutbox()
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
            // Validate ALL shapes before merging anything: a
            // malformed payload merged as "empty" deletes
            // synced state, and a partial merge leaves the
            // profile half-updated with a fresh sync stamp.
            guard let playbackList = playback
                    as? [[String: Any]],
                  let movieList = watchedMovies
                    as? [[String: Any]],
                  let showList = watchedShows
                    as? [[String: Any]] else {
                throw TraktError.malformedResponse
            }
            guard generation == sessionGeneration else {
                isSyncing = false
                return
            }
            store.applyTraktPull(
                playback: Array(playbackList.prefix(500)),
                watchedMovies: Array(movieList.prefix(10_000)),
                watchedShows: Array(showList.prefix(5_000)),
                profileID: profileID)
            let watchlistOK = await pullWatchlist(
                profileID: profileID, generation: generation)
            let ratingsOK = await pullRatings(
                profileID: profileID, generation: generation)
            guard generation == sessionGeneration else {
                isSyncing = false
                return
            }
            guard watchlistOK, ratingsOK else {
                // Partial pull: keep the error visible and do
                // not stamp a successful sync.
                isSyncing = false
                if pendingForcePull {
                    pendingForcePull = false
                    await pullSync(force: true)
                }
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
                ?? SecretRedactor.scrub(error.localizedDescription)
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
            && !isKidsProfile(profileID)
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
        enqueueTraktMutation(
            path: path, body: identity.watchlistBody,
            profileID: profileID,
            watchlistMetaID: identity.localMetaID,
            watchlistAdded: added)
    }

    /// Pull the Trakt watchlist and merge both ways. Called from
    /// pullSync so it rides the same automatic triggers.
    @discardableResult
    func pullWatchlist(profileID: String? = nil,
                       generation: Int? = nil) async -> Bool {
        guard let store else { return false }
        let profileID = profileID ?? store.activeProfileID
        let generation = generation ?? sessionGeneration
        guard watchlistSyncAllowed(profileID: profileID) else {
            return true
        }
        do {
            let movies = try await authorizedJSON(
                method: "GET", path: "/sync/watchlist/movies")
            let shows = try await authorizedJSON(
                method: "GET", path: "/sync/watchlist/shows")
            // Both must be arrays before merging: merging a
            // malformed-as-empty watchlist deletes every
            // previously synced item locally.
            guard let movieList = movies as? [[String: Any]],
                  let showList = shows as? [[String: Any]]
            else { throw TraktError.malformedResponse }
            var remote: [MediaCollection.Item] = []
            var aliases: [String: [String]] = [:]
            for entry in movieList.prefix(2_000) {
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
            for entry in showList.prefix(2_000) {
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
            guard generation == sessionGeneration else {
                return false
            }
            let unsyncedLocal = store.applyTraktWatchlist(
                remote: remote, aliases: aliases,
                profileID: profileID)
            // Local additions Trakt has not seen yet go up now,
            // still attributed to the originating profile.
            for item in unsyncedLocal.prefix(500) {
                pushWatchlistChange(metaID: item.metaID,
                                    type: item.type, added: true,
                                    profileID: profileID)
            }
            return true
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription
                ?? SecretRedactor.scrub(error.localizedDescription)
            return false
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
            name: String(
                (object["title"] as? String ?? metaID).prefix(300)),
            poster: nil)
    }

    /// Upcoming episodes/movies from the user's Trakt calendar
    /// (next `days` days). Empty when not connected.
    func fetchCalendar(days: Int = 14) async -> [TraktCalendarEntry] {
        await fetchCalendarResult(days: days).entries
    }

    /// Calendar with the error from THIS load, so callers do
    /// not have to diff `lastError` (a repeated identical
    /// error was invisible, and an unrelated error could be
    /// misattributed to the calendar).
    func fetchCalendarResult(days: Int = 14) async
        -> (entries: [TraktCalendarEntry], error: String?) {
        guard isConnected else { return ([], nil) }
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
            guard let showList = shows as? [[String: Any]]
            else { throw TraktError.malformedResponse }
            for entry in showList.prefix(500) {
                guard let show = entry["show"] as? [String: Any],
                      let ids = show["ids"] as? [String: Any],
                      let metaID = Self.metaID(fromIDs: ids),
                      let airDate = Self.parseDate(
                        entry["first_aired"] as? String)
                else { continue }
                let episode = entry["episode"] as? [String: Any] ?? [:]
                let season = (episode["season"] as? NSNumber)?.intValue
                let number = (episode["number"] as? NSNumber)?.intValue
                var label = String(
                    (episode["title"] as? String ?? "").prefix(160))
                if let season, let number,
                   (0...100).contains(season),
                   (1...10_000).contains(number) {
                    label = "S\(season) E\(number)"
                        + (label.isEmpty ? "" : " — \(label)")
                }
                entries.append(TraktCalendarEntry(
                    metaID: metaID, type: "series",
                    showName: String(
                        (show["title"] as? String ?? metaID)
                            .prefix(200)),
                    episodeLabel: label, airDate: airDate))
            }
            let movies = try await authorizedJSON(
                method: "GET",
                path: "/calendars/my/movies/\(start)/\(days)?extended=full")
            guard let movieList = movies as? [[String: Any]]
            else { throw TraktError.malformedResponse }
            for entry in movieList.prefix(500) {
                guard let movie = entry["movie"] as? [String: Any],
                      let ids = movie["ids"] as? [String: Any],
                      let metaID = Self.metaID(fromIDs: ids),
                      let airDate = Self.parseDate(
                        entry["release_date"] as? String)
                else { continue }
                entries.append(TraktCalendarEntry(
                    metaID: metaID, type: "movie",
                    showName: String(
                        (movie["title"] as? String ?? metaID)
                            .prefix(200)),
                    episodeLabel: "", airDate: airDate))
            }
            // Dedupe identical entries, soonest first, capped.
            var seen = Set<String>()
            let unique = entries.filter {
                seen.insert($0.id).inserted
            }
            return (Array(unique.sorted {
                $0.airDate < $1.airDate
            }.prefix(500)), nil)
        } catch {
            let message = (error as? LocalizedError)?
                .errorDescription
                ?? SecretRedactor.scrub(error.localizedDescription)
            lastError = message
            return ([], message)
        }
    }

    /// Trakt recommendations (movies + shows). Posters are not part of
    /// the Trakt payload; the UI resolves them via add-on meta lookup.
    func fetchRecommendations(limit: Int = 20)
        async -> [TraktRecommendation] {
        guard isConnected,
              let store,
              !isKidsProfile(store.activeProfileID)
        else { return [] }
        let limit = min(max(limit, 1), 100)
        var result: [TraktRecommendation] = []
        do {
            let movies = try await authorizedJSON(
                method: "GET",
                path: "/recommendations/movies?limit=\(limit)"
                    + "&ignore_collected=false&extended=full")
            guard let movieList = movies as? [[String: Any]]
            else { throw TraktError.malformedResponse }
            for object in movieList.prefix(limit) {
                if let rec = Self.recommendation(object, type: "movie") {
                    result.append(rec)
                }
            }
            let shows = try await authorizedJSON(
                method: "GET",
                path: "/recommendations/shows?limit=\(limit)"
                    + "&ignore_collected=false&extended=full")
            guard let showList = shows as? [[String: Any]]
            else { throw TraktError.malformedResponse }
            for object in showList.prefix(limit) {
                if let rec = Self.recommendation(object, type: "series") {
                    result.append(rec)
                }
            }
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription
                ?? SecretRedactor.scrub(error.localizedDescription)
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
    }

    private static func recommendation(_ object: [String: Any],
                                       type: String)
        -> TraktRecommendation? {
        guard let ids = object["ids"] as? [String: Any],
              let metaID = metaID(fromIDs: ids) else { return nil }
        let year = (object["year"] as? NSNumber)?.intValue
        let runtime = (object["runtime"] as? NSNumber)?.intValue
        return TraktRecommendation(
            metaID: metaID,
            type: type,
            name: String(
                (object["title"] as? String ?? metaID).prefix(300)),
            year: year.flatMap {
                (1880...2100).contains($0) ? $0 : nil
            },
            overview: (object["overview"] as? String)
                .map { String($0.prefix(2_000)) },
            genres: Array((object["genres"] as? [String] ?? [])
                .prefix(12).map { String($0.prefix(60)) }),
            runtimeMinutes: runtime.flatMap {
                (1...1_440).contains($0) ? $0 : nil
            })
    }

    /// Lifetime Trakt stats for the signed-in user.
    func fetchStats() async -> TraktStatsSummary? {
        guard isConnected, let store,
              !isKidsProfile(store.activeProfileID)
        else { return nil }
        do {
            let json = try await authorizedJSON(
                method: "GET", path: "/users/me/stats")
            guard let dict = json as? [String: Any] else { return nil }
            func section(_ name: String) -> [String: Any] {
                dict[name] as? [String: Any] ?? [:]
            }
            func int(_ dict: [String: Any], _ key: String) -> Int {
                min(max((dict[key] as? NSNumber)?.intValue ?? 0,
                        0), 100_000_000)
            }
            return TraktStatsSummary(
                moviesWatched: int(section("movies"), "watched"),
                movieMinutes: int(section("movies"), "minutes"),
                episodesWatched: int(section("episodes"), "watched"),
                episodeMinutes: int(section("episodes"), "minutes"),
                showsWatched: int(section("shows"), "watched"))
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription
                ?? SecretRedactor.scrub(error.localizedDescription)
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
           (1...999_999_999).contains(tmdb) {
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
           (1...999_999_999).contains(tmdb) {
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
        // Date-only = local calendar day, not UTC midnight.
        day.timeZone = TimeZone.current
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
              rating.isFinite, rating > 0, rating <= 10
        else { return nil }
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
              !isKidsProfile(profileID ?? store.activeProfileID),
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
        enqueueTraktMutation(
            path: path, body: body,
            profileID: profileID ?? store.activeProfileID)
    }

    /// Pull personal ratings; remote wins for known titles, local-
    /// only ratings are pushed up (with type from local collections;
    /// unknown-type ratings stay local until the title is opened).
    @discardableResult
    func pullRatings(profileID: String? = nil,
                     generation: Int? = nil) async -> Bool {
        guard let store, isConnected, !store.isGuestMode else {
            return false
        }
        let profileID = profileID ?? store.activeProfileID
        let generation = generation ?? sessionGeneration
        guard !isKidsProfile(profileID) else { return true }
        do {
            var remote: [(metaID: String, type: String,
                          stars: Int, aliases: [String])] = []
            for (path, type) in [
                ("/sync/ratings/movies", "movie"),
                ("/sync/ratings/shows", "series")] {
                let raw = try await authorizedJSON(
                    method: "GET", path: path)
                guard let list = raw as? [[String: Any]] else {
                    throw TraktError.malformedResponse
                }
                for entry in list.prefix(5_000) {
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
            guard generation == sessionGeneration else {
                return false
            }
            let localOnly = store.applyTraktRatings(
                remote: remote, profileID: profileID)
            for (metaID, stars) in localOnly.prefix(500) {
                guard let type = store.knownType(
                        metaID: metaID, profileID: profileID)
                else { continue }
                pushPersonalRating(metaID: metaID, type: type,
                                   stars: stars,
                                   profileID: profileID)
            }
            return true
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription
                ?? SecretRedactor.scrub(error.localizedDescription)
            return false
        }
    }
}
