import CoreDomain
import Foundation

/// The limited-goal resume's attempts, kept across launches (TC#140): an app restart neither resets the wait
/// between attempts nor the cap, and the cap notice and each parking notice go out once. Before, the count
/// lived only in memory, so every launch started a fresh, unbounded series of attempts.
extension CockpitLimitedClaudeGoalResume {
    struct Record: Codable, Equatable {
        var count = 0
        var lastAttemptAt: Date?
        /// Set before the cap notice goes out: a crash in between never posts it twice.
        var capNoticed = false
        /// The reset the last parking notice named.
        var parkNoticedUntil: Date?
        var touched = Date.distantPast
    }

    static let recordsKey = "cockpit.limited-goal.attempts"
    /// Longer than a weekly reset: a tile parked for a week keeps its count.
    nonisolated static let recordMemory: TimeInterval = 14 * 24 * 60 * 60

    static func record(_ session: SessionID, defaults: UserDefaults = .cockpit) -> Record? {
        records(defaults)[session.rawValue.uuidString]
    }

    static func noteAttempt(_ session: SessionID, now: Date = Date(), defaults: UserDefaults = .cockpit) {
        updateRecord(session, now: now, defaults: defaults) {
            $0.count += 1
            $0.lastAttemptAt = now
        }
    }

    /// True once per series of attempts; recorded before the caller posts the notice.
    static func claimCapNotice(_ session: SessionID, now: Date = Date(), defaults: UserDefaults = .cockpit) -> Bool {
        var claimed = false
        updateRecord(session, now: now, defaults: defaults) {
            claimed = !$0.capNoticed
            $0.capNoticed = true
        }
        return claimed
    }

    /// True once per named reset; recorded before the caller posts the notice.
    static func claimParkNotice(
        _ session: SessionID, until reset: Date, now: Date = Date(), defaults: UserDefaults = .cockpit,
    ) -> Bool {
        var claimed = false
        updateRecord(session, now: now, defaults: defaults) {
            claimed = $0.parkNoticedUntil != reset
            $0.parkNoticedUntil = reset
        }
        return claimed
    }

    /// The tile went on past its limit: the next limit starts a new series with a new budget.
    static func clearRecord(_ session: SessionID, defaults: UserDefaults = .cockpit) {
        var stored = records(defaults)
        guard stored.removeValue(forKey: session.rawValue.uuidString) != nil else { return }
        save(stored, defaults)
    }

    private static func updateRecord(
        _ session: SessionID, now: Date, defaults: UserDefaults, _ change: (inout Record) -> Void,
    ) {
        var stored = records(defaults).filter { now.timeIntervalSince($0.value.touched) < recordMemory }
        var record = stored[session.rawValue.uuidString] ?? Record()
        change(&record)
        record.touched = now
        stored[session.rawValue.uuidString] = record
        save(stored, defaults)
    }

    private static func records(_ defaults: UserDefaults) -> [String: Record] {
        guard let data = defaults.data(forKey: recordsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: Record].self, from: data)) ?? [:]
    }

    private static func save(_ stored: [String: Record], _ defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults.set(data, forKey: recordsKey)
    }
}
