import CoreDomain
import Foundation

/// Failed automatic limit switches per session and target account, persisted. A switch that rolls back
/// leaves the session limited on its account, so every new episode (the next 429, an app restart) tried
/// the same failing switch again: four OpenCode tiles stopped and restarted on 9.11.2026 for hours, each
/// time with "Wechselbindung widersprüchlich" (TC#35). After a failure the next automatic attempt for the
/// same session from the same account to the same target waits 15 min, then twice as long each time (at
/// most 6 h); from the third failure on the user hears once that the automatic switch is held, with its
/// reason. A switch the user chooses is never held, and any applied switch clears the session's records.
/// Another target (the next group member, the account's own free → Go route) is a different attempt and
/// never waits for this one.
enum CockpitLimitSwitchBackoff {
    static let key = "cockpit.limit-switch-failures"
    static let firstDelay: TimeInterval = 15 * 60
    static let longestDelay: TimeInterval = 6 * 60 * 60
    /// The failure from which on the hold is told to the user.
    static let heldAfter = 3

    struct Failure: Codable, Equatable {
        let account: UUID
        let count: Int
        let at: Date
        let reason: String
    }

    static func delay(after count: Int) -> TimeInterval {
        min(firstDelay * pow(2, Double(max(0, count - 1))), longestDelay)
    }

    /// The record for this session from this account to this target; one left on another account no longer
    /// counts.
    static func failure(
        _ session: SessionID, account: AccountID, target: AccountID, defaults: UserDefaults = .cockpit,
    ) -> Failure? {
        stored(defaults)[entry(session, target: target)].flatMap { $0.account == account.rawValue ? $0 : nil }
    }

    /// Until when an automatic switch of this session from this account to this target waits; nil when it may
    /// run now.
    static func heldUntil(
        _ session: SessionID, account: AccountID, target: AccountID, now: Date = Date(),
        defaults: UserDefaults = .cockpit,
    ) -> Date? {
        guard let failure = failure(session, account: account, target: target, defaults: defaults) else {
            return nil
        }
        // A clock set back never stretches the wait beyond one full delay.
        let until = min(failure.at, now).addingTimeInterval(delay(after: failure.count))
        return until > now ? until : nil
    }

    /// Records one failed automatic switch and returns the record.
    @discardableResult
    static func record(
        _ session: SessionID, account: AccountID, target: AccountID, reason: String, now: Date = Date(),
        defaults: UserDefaults = .cockpit,
    ) -> Failure {
        var entries = stored(defaults)
        let count = (failure(session, account: account, target: target, defaults: defaults)?.count ?? 0) + 1
        let record = Failure(account: account.rawValue, count: count, at: now, reason: reason)
        entries[entry(session, target: target)] = record
        write(entries, defaults: defaults)
        return record
    }

    /// Every record of the session: an applied switch leaves no earlier failure counting on.
    static func clear(_ session: SessionID, defaults: UserDefaults = .cockpit) {
        let entries = stored(defaults)
        let kept = entries.filter { key, _ in owner(key) != session }
        guard kept.count != entries.count else { return }
        write(kept, defaults: defaults)
    }

    /// Records of sessions that no longer exist go with the next pass.
    static func forget(except live: Set<SessionID>, defaults: UserDefaults = .cockpit) {
        let entries = stored(defaults)
        let kept = entries.filter { key, _ in owner(key).map(live.contains) ?? false }
        guard kept.count != entries.count else { return }
        write(kept, defaults: defaults)
    }

    private static func entry(_ session: SessionID, target: AccountID) -> String {
        session.rawValue.uuidString + "/" + target.rawValue.uuidString
    }

    private static func owner(_ key: String) -> SessionID? {
        key.split(separator: "/").first.flatMap { UUID(uuidString: String($0)) }.map(SessionID.init(rawValue:))
    }

    private static func stored(_ defaults: UserDefaults) -> [String: Failure] {
        guard let data = defaults.data(forKey: key),
              let entries = try? JSONDecoder().decode([String: Failure].self, from: data) else { return [:] }
        return entries
    }

    private static func write(_ entries: [String: Failure], defaults: UserDefaults) {
        guard !entries.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
    }
}
