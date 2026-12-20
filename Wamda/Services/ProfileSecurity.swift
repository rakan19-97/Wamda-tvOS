import Foundation
import CryptoKit

// MARK: - Profile PIN lock
//
// Optional 4-digit PIN per profile. Only a salted SHA-256 hash is
// stored, in the Keychain (never UserDefaults, never exported
// settings). A PIN gates: switching INTO that profile, leaving a
// kids profile, and opening Settings from a kids profile (parent
// PIN = any non-kids profile's PIN, or the kids profile's own PIN).
// If no PIN exists anywhere, nothing is locked — no lockout trap.

enum ProfileSecurity {
    private static func key(profileID: String) -> String {
        "profile.\(profileID).pinHash"
    }

    static func hasPIN(profileID: String) -> Bool {
        KeychainStore.load(key(profileID: profileID)) != nil
    }

    @discardableResult
    static func setPIN(_ pin: String, profileID: String) -> Bool {
        guard isValidPINFormat(pin) else { return false }
        let salt = UUID().uuidString
        let hash = hash(pin: pin, salt: salt)
        KeychainStore.save("\(salt):\(hash)",
                           for: key(profileID: profileID))
        return true
    }

    static func removePIN(profileID: String) {
        KeychainStore.delete(key(profileID: profileID))
    }

    static func verify(pin: String, profileID: String) -> Bool {
        guard let stored = KeychainStore.load(key(profileID: profileID))
        else { return false }
        let parts = stored.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return false }
        return hash(pin: pin, salt: String(parts[0])) == String(parts[1])
    }

    /// True when the PIN matches any of the given profiles.
    static func verify(pin: String, anyOf profileIDs: [String]) -> Bool {
        profileIDs.contains { verify(pin: pin, profileID: $0) }
    }

    static func isValidPINFormat(_ pin: String) -> Bool {
        pin.count == 4 && pin.allSatisfy { $0.isNumber }
    }

    private static func hash(pin: String, salt: String) -> String {
        let digest = SHA256.hash(data: Data("\(salt)|\(pin)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
