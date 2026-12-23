import Foundation
import CryptoKit
import Security

// MARK: - Profile PIN lock
//
// Optional 4-digit PIN per profile. Only a salted, iterated
// SHA-256 hash is stored, in the Keychain (never UserDefaults,
// never exported settings). A PIN gates: switching INTO that
// profile, leaving a kids profile, and opening Settings from a
// kids profile (parent PIN = a NON-kids profile's PIN; the kids
// profile's own PIN is not a parent credential). If no PIN
// exists anywhere, nothing is locked — no lockout trap.
//
// Failed attempts are counted per profile in the Keychain (so
// relaunching the app does not reset them): 5 failures lock
// verification for 60 s, doubling on each further lockout up
// to 15 minutes. A successful verify clears the counter.

enum ProfileSecurity {
    private static func key(profileID: String) -> String {
        "profile.\(profileID).pinHash"
    }
    private static func attemptsKey(profileID: String) -> String {
        "profile.\(profileID).pinAttempts"
    }

    /// Iterated hashing: a 4-digit PIN has only 10k candidates,
    /// so a single SHA-256 round falls instantly if the hash
    /// ever leaks. 10k rounds is still instant on Apple TV.
    private static let hashRounds = 10_000
    private static let maxFailures = 5
    private static let baseLockSeconds: Double = 60
    private static let maxLockSeconds: Double = 15 * 60

    static func hasPIN(profileID: String) -> Bool {
        // A malformed stored value can never verify; treating
        // it as "PIN set" would lock the profile forever.
        guard let stored = KeychainStore.load(
            key(profileID: profileID)) else { return false }
        return parse(stored) != nil
    }

    /// True only when the Keychain write verified. Callers
    /// must not claim "PIN set" on false.
    @discardableResult
    static func setPIN(_ pin: String, profileID: String) -> Bool {
        guard isValidPINFormat(pin) else { return false }
        var random = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(
            kSecRandomDefault, random.count, &random)
        let salt = status == errSecSuccess
            ? Data(random).base64EncodedString()
            : UUID().uuidString
        let digest = hash(pin: pin, salt: salt,
                          rounds: hashRounds)
        guard KeychainStore.save(
            "v2:\(salt):\(digest)",
            for: key(profileID: profileID)) else { return false }
        clearAttempts(profileID: profileID)
        return true
    }

    /// True only when the PIN (and its attempt counter) are
    /// actually gone from the Keychain.
    @discardableResult
    static func removePIN(profileID: String) -> Bool {
        let removed = KeychainStore.delete(
            key(profileID: profileID))
        clearAttempts(profileID: profileID)
        return removed
    }

    static func verify(pin: String, profileID: String) -> Bool {
        guard isValidPINFormat(pin),
              let stored = KeychainStore.load(
                key(profileID: profileID)),
              let parsed = parse(stored) else { return false }
        if isLockedOut(profileID: profileID) { return false }
        let candidate = hash(pin: pin, salt: parsed.salt,
                             rounds: parsed.rounds)
        if constantTimeEqual(candidate, parsed.digest) {
            clearAttempts(profileID: profileID)
            return true
        }
        recordFailure(profileID: profileID)
        return false
    }

    /// True when the PIN matches any of the given profiles.
    /// The matching profile is the first that verifies; a
    /// failure is recorded against EVERY candidate (the
    /// guesser is attacking the whole accepted set), but a
    /// lockout on one candidate must not block a correct PIN
    /// for another, so locked candidates are skipped rather
    /// than failing the whole challenge.
    static func verify(pin: String, anyOf profileIDs: [String]) -> Bool {
        matchingProfile(pin: pin, anyOf: profileIDs) != nil
    }

    /// Which of the given profiles the PIN belongs to, if any.
    /// Lets the caller distinguish "parent PIN entered" from
    /// "target profile's own PIN entered".
    static func matchingProfile(pin: String,
                                anyOf profileIDs: [String])
        -> String? {
        guard isValidPINFormat(pin) else { return nil }
        var candidates: [(id: String, salt: String,
                          digest: String, rounds: Int)] = []
        for profileID in profileIDs {
            guard let stored = KeychainStore.load(
                    key(profileID: profileID)),
                  let parsed = parse(stored),
                  !isLockedOut(profileID: profileID)
            else { continue }
            candidates.append((profileID, parsed.salt,
                               parsed.digest, parsed.rounds))
        }
        for candidate in candidates {
            let digest = hash(pin: pin, salt: candidate.salt,
                              rounds: candidate.rounds)
            if constantTimeEqual(digest, candidate.digest) {
                clearAttempts(profileID: candidate.id)
                return candidate.id
            }
        }
        if !candidates.isEmpty {
            for candidate in candidates {
                recordFailure(profileID: candidate.id)
            }
        }
        return nil
    }

    static func isValidPINFormat(_ pin: String) -> Bool {
        // ASCII digits only: Character.isNumber also accepts
        // Arabic-Indic and other Unicode digits, which the PIN
        // pad can never produce.
        pin.unicodeScalars.count == 4
            && pin.unicodeScalars.allSatisfy {
                (48...57).contains($0.value)
            }
    }

    // MARK: Stored format

    /// "v2:<salt>:<hex digest>" (iterated) or the legacy
    /// "<salt>:<hex digest>" (single round, pre-v2 saves).
    private static func parse(_ stored: String)
        -> (salt: String, digest: String, rounds: Int)? {
        let parts = stored.split(
            separator: ":", omittingEmptySubsequences: false)
        if parts.count == 3, parts[0] == "v2" {
            let salt = String(parts[1])
            let digest = String(parts[2])
            guard !salt.isEmpty, isHexDigest(digest) else {
                return nil
            }
            return (salt, digest, hashRounds)
        }
        if parts.count == 2 {
            let salt = String(parts[0])
            let digest = String(parts[1])
            guard !salt.isEmpty, isHexDigest(digest) else {
                return nil
            }
            return (salt, digest, 1)
        }
        return nil
    }

    private static func isHexDigest(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy {
            $0.isNumber || ("a"..."f").contains($0)
        }
    }

    private static func hash(pin: String, salt: String,
                             rounds: Int) -> String {
        var digest = SHA256.hash(
            data: Data("\(salt)|\(pin)".utf8))
        if rounds > 1 {
            for _ in 1..<rounds {
                digest = SHA256.hash(data: Data(digest))
            }
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEqual(_ lhs: String,
                                          _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }

    // MARK: Attempt lockout (Keychain-persisted)

    /// Stored as "<failures>:<lockUntilEpoch>:<lockouts>".
    private struct Attempts {
        var failures = 0
        var lockUntil: Double = 0
        var lockouts = 0
    }

    private static func loadAttempts(profileID: String)
        -> Attempts {
        guard let raw = KeychainStore.load(
            attemptsKey(profileID: profileID)) else {
            return Attempts()
        }
        let parts = raw.split(separator: ":")
        guard parts.count == 3,
              let failures = Int(parts[0]),
              let lockUntil = Double(parts[1]),
              let lockouts = Int(parts[2]),
              failures >= 0, failures < 1_000,
              lockouts >= 0, lockouts < 1_000,
              lockUntil.isFinite else { return Attempts() }
        return Attempts(failures: failures,
                        lockUntil: lockUntil,
                        lockouts: lockouts)
    }

    private static func saveAttempts(_ attempts: Attempts,
                                     profileID: String) {
        KeychainStore.save(
            "\(attempts.failures):\(attempts.lockUntil)"
                + ":\(attempts.lockouts)",
            for: attemptsKey(profileID: profileID))
    }

    private static func isLockedOut(profileID: String) -> Bool {
        let attempts = loadAttempts(profileID: profileID)
        let now = Date().timeIntervalSince1970
        // A lock timestamp absurdly far in the future (clock
        // moved backwards) must not lock the profile for days.
        guard attempts.lockUntil <= now + maxLockSeconds
        else { return false }
        return attempts.lockUntil > now
    }

    private static func recordFailure(profileID: String) {
        var attempts = loadAttempts(profileID: profileID)
        attempts.failures += 1
        if attempts.failures >= maxFailures {
            attempts.failures = 0
            attempts.lockouts += 1
            let shift = min(attempts.lockouts - 1, 4)
            let lock = min(baseLockSeconds
                * Double(1 << shift), maxLockSeconds)
            attempts.lockUntil = Date()
                .timeIntervalSince1970 + lock
        }
        saveAttempts(attempts, profileID: profileID)
    }

    private static func clearAttempts(profileID: String) {
        KeychainStore.delete(attemptsKey(profileID: profileID))
    }
}
