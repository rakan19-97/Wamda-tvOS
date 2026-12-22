import Foundation
import Security

// MARK: - Keychain

/// Minimal Keychain wrapper for secrets (account tokens, Trakt/TMDB tokens).
/// Secrets are never stored in code, UserDefaults, or exported settings.
///
/// Signing note (item 16): no explicit access group is set, so items
/// live in the default group `<TeamID>.<bundleID>`. If Signulous
/// re-signs with a different team or bundle ID, previously saved
/// keys become inaccessible and accounts look disconnected — that
/// is an identity change, not data the app can recover. Keeping
/// the same bundle ID + certificate across updates avoids it.
enum KeychainStore {
    private static let service = "com.rakan.wamda"

    /// Returns false when the Keychain rejected the write (e.g.
    /// stripped entitlements) instead of failing silently.
    /// Updates in place first: the old delete-then-add order
    /// destroyed the previous secret whenever the add failed.
    /// Success is verified by reading the value back, so a
    /// "saved" key that is not actually readable (access-group
    /// mismatch after re-signing) is reported as failure.
    @discardableResult
    static func save(_ value: String, for key: String) -> Bool {
        guard !value.isEmpty else { return delete(key) }
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        // Update carries only the value: changing accessibility
        // via SecItemUpdate is rejected on some OS versions,
        // which would fail every overwrite of an existing key.
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        var status = SecItemUpdate(query as CFDictionary,
                                   attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            for (name, attribute) in attributes {
                add[name] = attribute
            }
            add[kSecAttrAccessible as String] =
                kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(add as CFDictionary, nil)
            if status == errSecDuplicateItem {
                // Raced with another writer: update what is there.
                status = SecItemUpdate(query as CFDictionary,
                                       attributes as CFDictionary)
            }
        }
        guard status == errSecSuccess else { return false }
        return load(key) == value
    }

    static func load(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item)
                == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    /// True only when the item is gone afterwards (already-absent
    /// counts). Callers that report "disconnected / key removed"
    /// must check this instead of assuming the delete worked.
    @discardableResult
    static func delete(_ key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess
                || status == errSecItemNotFound else { return false }
        return load(key) == nil
    }

    enum Keys {
        static func accountToken(_ provider: AccountProvider) -> String {
            "account.\(provider.rawValue).token"
        }
        /// Stremio authKey (Keychain only; the password is never stored).
        static let stremioAuthKey = "account.stremio.token"
        /// Display label (email) for the connected Stremio account.
        static let stremioAccountLabel = "account.stremio.label"
        static let realDebridAPIKey = "debrid.realDebrid.apiKey"
        static let torBoxAPIKey = "debrid.torBox.apiKey"
        static let traktToken = "sync.trakt.token"
        // Trakt OAuth (user's own API app; see TraktService). All of
        // these live in the Keychain only — never code or UserDefaults.
        static let traktClientID = "sync.trakt.clientID"
        static let traktClientSecret = "sync.trakt.clientSecret"
        static let traktAccessToken = "sync.trakt.accessToken"
        static let traktRefreshToken = "sync.trakt.refreshToken"
        static let traktTokenExpiry = "sync.trakt.tokenExpiry"
        static let tmdbToken = "sync.tmdb.token"
        static let omdbAPIKey = "ratings.omdb.apiKey"
    }
}

// MARK: - Account services (Stremio / Nuvio)

enum AccountConnectionState: Equatable, Sendable {
    case disconnected
    case connected(accountLabel: String)
    /// Kept for compatibility; no provider uses it any more.
    case pendingVerification
}

enum AccountError: LocalizedError, Sendable {
    case needsCredentials(AccountProvider)
    case invalidCredentials
    case notConnected(AccountProvider)
    case server(String)
    case network(String)
    /// The credential could not be written to (or removed from)
    /// the Keychain, so claiming "connected" would be a lie.
    case keychainWriteFailed
    /// Nuvio has no verifiable public account API; the UI explains
    /// the working alternatives instead of inventing endpoints.
    case nuvioNoPublicAPI

    var errorDescription: String? {
        switch self {
        case .needsCredentials(let provider):
            return "أدخل بريد وكلمة مرور حساب \(provider.label) ثم اضغط ربط الحساب."
        case .invalidCredentials:
            return "البريد أو كلمة المرور غير صحيحة. تأكد منها وحاول مرة ثانية."
        case .notConnected(let provider):
            return "حساب \(provider.label) غير مرتبط بعد."
        case .server(let message):
            return "رد الخادم بخطأ: \(message)"
        case .keychainWriteFailed:
            return "تعذر حفظ بيانات الحساب في Keychain على هذا الجهاز، فما اعتبرنا الحساب مرتبطًا. جرّب مرة ثانية."
        case .network(let message):
            return "تعذر الاتصال بالخادم. تأكد من الإنترنت وحاول مرة ثانية. (\(message))"
        case .nuvioNoPublicAPI:
            return "Nuvio ما يوفر واجهة حسابات عامة موثقة نقدر نربطها بأمان، فما اخترعنا طريقة دخول غير رسمية. البديل اللي يشتغل الآن: أضف إضافاتك برابط manifest من قسم الإضافات، أو اربط حساب Stremio — نفس مجموعة الإضافات تتزامن منه مباشرة."
        }
    }
}

/// A provider account that can supply the user's add-on collection.
/// Only officially documented / verified flows are implemented.
protocol AccountService {
    var provider: AccountProvider { get }
    var state: AccountConnectionState { get }
    /// False when a stored credential could not be removed.
    @discardableResult
    func disconnect() -> Bool
    /// Manifest URLs of the account's add-on collection.
    func fetchAddonManifestURLs() async throws -> [String]
}

// MARK: Stremio (official account API, api.strem.io)

/// Stremio account via the official API:
/// POST /api/login {email, password} -> result.authKey + user
/// POST /api/addonCollectionGet {authKey, update:true}
///      -> result.addons[].transportUrl
/// POST /api/logout {authKey}
/// The password is used for the login call only and never stored;
/// the authKey lives in the Keychain only.
struct StremioAccountService: AccountService {
    let provider: AccountProvider = .stremio
    private static let baseURL = "https://api.strem.io"

    var state: AccountConnectionState {
        guard KeychainStore.load(KeychainStore.Keys.stremioAuthKey) != nil
        else { return .disconnected }
        let label = KeychainStore.load(KeychainStore.Keys.stremioAccountLabel)
            ?? "Stremio"
        return .connected(accountLabel: label)
    }

    /// Log in and store only the authKey (+ email label) in Keychain.
    /// Returns the account label on success.
    @discardableResult
    func login(email: String, password: String) async throws -> String {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !password.isEmpty else {
            throw AccountError.needsCredentials(.stremio)
        }
        let json = try await Self.post(
            path: "/api/login",
            body: ["email": trimmedEmail, "password": password])
        guard let result = json["result"] as? [String: Any],
              let authKey = result["authKey"] as? String, !authKey.isEmpty
        else {
            throw AccountError.invalidCredentials
        }
        var label = trimmedEmail
        if let user = result["user"] as? [String: Any],
           let userEmail = user["email"] as? String, !userEmail.isEmpty {
            label = userEmail
        }
        guard KeychainStore.save(
                authKey, for: KeychainStore.Keys.stremioAuthKey)
        else { throw AccountError.keychainWriteFailed }
        // The label is cosmetic; failing to store it must not
        // discard a working authKey, but a stale label from a
        // previous account must not survive either.
        if !KeychainStore.save(
            label, for: KeychainStore.Keys.stremioAccountLabel) {
            KeychainStore.delete(KeychainStore.Keys.stremioAccountLabel)
        }
        return label
    }

    func fetchAddonManifestURLs() async throws -> [String] {
        guard let authKey = KeychainStore.load(
            KeychainStore.Keys.stremioAuthKey) else {
            throw AccountError.notConnected(.stremio)
        }
        let json = try await Self.post(
            path: "/api/addonCollectionGet",
            body: ["authKey": authKey, "update": true])
        guard let result = json["result"] as? [String: Any],
              let addons = result["addons"] as? [[String: Any]] else {
            throw AccountError.server("استجابة مجموعة الإضافات غير مفهومة")
        }
        var urls: [String] = []
        var seen = Set<String>()
        for addon in addons {
            guard let raw = addon["transportUrl"] as? String else {
                continue
            }
            let url = raw.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !url.isEmpty, seen.insert(url).inserted else {
                continue
            }
            urls.append(url)
            // A corrupt/hostile collection must not turn into an
            // unbounded import loop.
            if urls.count >= 100 { break }
        }
        return urls
    }

    /// Best-effort server logout, then always clear the Keychain.
    func logout() async {
        if let authKey = KeychainStore.load(KeychainStore.Keys.stremioAuthKey) {
            _ = try? await Self.post(
                path: "/api/logout", body: ["authKey": authKey])
        }
        disconnect()
    }

    @discardableResult
    func disconnect() -> Bool {
        let removedKey = KeychainStore.delete(
            KeychainStore.Keys.stremioAuthKey)
        let removedLabel = KeychainStore.delete(
            KeychainStore.Keys.stremioAccountLabel)
        return removedKey && removedLabel
    }

    private static func post(path: String,
                             body: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: baseURL + path) else {
            throw AccountError.server("رابط الخادم غير صالح")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONSerialization.data(
                withJSONObject: body)
        } catch {
            throw AccountError.server("تعذر تجهيز طلب الحساب")
        }
        request.timeoutInterval = 30
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw AccountError.network(error.localizedDescription)
        }
        let json = (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any] ?? [:]
        if let error = json["error"] as? [String: Any] {
            let message = (error["message"] as? String) ?? "خطأ غير معروف"
            if path == "/api/login" {
                throw AccountError.invalidCredentials
            }
            throw AccountError.server(message)
        }
        if let http = response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            if path == "/api/login" {
                throw AccountError.invalidCredentials
            }
            throw AccountError.server("HTTP \(http.statusCode)")
        }
        return json
    }
}

// MARK: Nuvio (no verifiable public account API)

/// Nuvio exposes no verifiable public account API, so Wamda does not
/// invent endpoints or ask for Nuvio credentials. The connect button
/// opens a clear explanation plus the working alternatives
/// (manifest-link import, or Stremio account sync of the same
/// collection). See AccountError.nuvioNoPublicAPI.
struct NuvioAccountService: AccountService {
    let provider: AccountProvider = .nuvio

    var state: AccountConnectionState { .disconnected }

    @discardableResult
    func disconnect() -> Bool {
        KeychainStore.delete(KeychainStore.Keys.accountToken(.nuvio))
    }

    func fetchAddonManifestURLs() async throws -> [String] {
        throw AccountError.nuvioNoPublicAPI
    }
}

enum AccountServices {
    static func service(for provider: AccountProvider) -> any AccountService {
        switch provider {
        case .stremio: return StremioAccountService()
        case .nuvio: return NuvioAccountService()
        }
    }
}

// MARK: - TMDB sync (settings + token storage only, engine pending)

enum SyncService {
    /// Whether Trakt is connected (OAuth tokens in Keychain). The Trakt
    /// engine itself lives in TraktService.swift.
    static func hasTraktToken() -> Bool {
        KeychainStore.load(KeychainStore.Keys.traktAccessToken) != nil
    }

    static func hasTMDBToken() -> Bool {
        KeychainStore.load(KeychainStore.Keys.tmdbToken) != nil
    }
}
