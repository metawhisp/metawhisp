import CryptoKit
import Foundation

/// TASK-26 (owner decision 2) — an account's cloud dictation is used up for this paid period: until the period's end
/// the Pro proxy is not asked for that account's dictation, and dictation runs on this Mac, on the same hotkey. The
/// server says when the period ends (429 `dictation_limit`, `reset_at_ms`); the pause ends by itself then — no
/// relaunch, no click. A key of the user's own is not the plan's allowance and stays in use. Meeting audio is not
/// dictation: the pause is not its business.
///
/// The pause is the account's own (Codex app review 1, P1 1): it is kept with a digest of the license key the server
/// answered for, and another account signed in on this Mac — or a late answer for one signed out — pauses nothing.
/// Recorded where the server's answer is read (`limitReached`), so every caller of the cloud engine pauses alike.
///
/// Kept in UserDefaults, so a relaunch keeps it and the engine switch, which watches the defaults, follows it.
enum CloudDictationPause {
    struct Mark: Equatable {
        let until: Date
        /// SHA-256 of the license key, hex; empty for none. The key itself is never written here.
        let account: String
    }

    private static let key = "cloudDictationPause"

    static var mark: Mark? {
        get {
            guard let stored = UserDefaults.standard.dictionary(forKey: key), let until = stored["until"] as? Double,
                  let account = stored["account"] as? String else { return nil }
            return Mark(until: Date(timeIntervalSince1970: until), account: account)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(["until": newValue.until.timeIntervalSince1970, "account": newValue.account], forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    /// The server refused `account`'s dictation until `until`: the pause is recorded, and the error that says so is
    /// given back to throw.
    static func limitReached(until: Date, account: String?) -> TranscriptionError {
        mark = Mark(until: until, account: digest(account))
        return .cloudLimit(resetAt: until)
    }

    /// When `account`'s pause ends; nil when it has none now.
    static func pausedUntil(account: String?, now: Date = Date()) -> Date? {
        guard let mark, mark.account == digest(account), now < mark.until else { return nil }
        return mark.until
    }

    private static func digest(_ account: String?) -> String {
        guard let account, !account.isEmpty else { return "" }
        return SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
