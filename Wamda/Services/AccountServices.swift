import Foundation
import Security

// MARK: - Keychain

/// Minimal Keychain wrapper for secrets (account tokens, Trakt/TMDB tokens).
/// Secrets are never stored in code, UserDefaults, or exported settings.
enum KeychainStore {
    private static let service = "com.rakan.wamda"

    static func save(_ value: String, for key: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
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
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }

    enum Keys {
        static func accountToken(_ provider: AccountProvider) -> String {
            "account.\(provider.rawValue).token"
        }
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

enum AccountConnectionState: Equatable {
    case disconnected
    case connected(accountLabel: String)
    /// Auth flow not yet verified against official documentation.
    case pendingVerification
}

enum AccountError: LocalizedError {
    case pendingVerification(AccountProvider)

    var errorDescription: String? {
        switch self {
        case .pendingVerification(let provider):
            return "ربط حساب \(provider.label) لم يُفعَّل بعد — بانتظار التحقق من طريقة تسجيل الدخول الرسمية."
        }
    }
}

/// Abstraction over a provider account that can supply the user's add-ons
/// and library. Implementations must only use officially documented flows.
protocol AccountService {
    var provider: AccountProvider { get }
    var state: AccountConnectionState { get }
    /// Begin sign-in. Throws `AccountError.pendingVerification` until the
    /// provider's flow is verified and implemented.
    func connect() async throws
    func disconnect()
    /// Add-ons attached to the account, once connected.
    func fetchAccountAddons() async throws -> [InstalledAddon]
}

/// Stremio account — STUB. The add-on protocol is public (see AddonClient),
/// but account login/add-on sync is not documented in a stable public spec
/// we could verify while scaffolding, so no endpoints are invented here.
/// Working path today: import add-on manifest URLs manually.
struct StremioAccountService: AccountService {
    let provider: AccountProvider = .stremio

    var state: AccountConnectionState {
        KeychainStore.load(KeychainStore.Keys.accountToken(.stremio)) == nil
            ? .pendingVerification
            : .connected(accountLabel: "Stremio")
    }

    func connect() async throws {
        throw AccountError.pendingVerification(.stremio)
    }

    func disconnect() {
        KeychainStore.delete(KeychainStore.Keys.accountToken(.stremio))
    }

    func fetchAccountAddons() async throws -> [InstalledAddon] {
        throw AccountError.pendingVerification(.stremio)
    }
}

/// Nuvio account — STUB, same rationale as Stremio above.
struct NuvioAccountService: AccountService {
    let provider: AccountProvider = .nuvio

    var state: AccountConnectionState {
        KeychainStore.load(KeychainStore.Keys.accountToken(.nuvio)) == nil
            ? .pendingVerification
            : .connected(accountLabel: "Nuvio")
    }

    func connect() async throws {
        throw AccountError.pendingVerification(.nuvio)
    }

    func disconnect() {
        KeychainStore.delete(KeychainStore.Keys.accountToken(.nuvio))
    }

    func fetchAccountAddons() async throws -> [InstalledAddon] {
        throw AccountError.pendingVerification(.nuvio)
    }
}

enum AccountServices {
    static func service(for provider: AccountProvider) -> AccountService {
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
