import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// The account-level proof that a provider refused work for lack of credit ("Credit balance is too low"):
/// the time of the last real refusal per account, persisted. A tile's own read ends with its binding, so
/// a rollback or an app restart lost the proof and the next episode chose the same empty account again
/// (lead 2BFD4C58, 3.11. 17:15 and 4.11.2026 01:17). Candidate selection, the start check before the
/// source stops and the group's still-wanted check all read it through `accountOutOfCredit`.
enum CockpitAccountCreditRefusals {
    static let key = "cockpit.account-credit-refusals"

    /// A top-up happens at the provider and leaves nothing the Cockpit could read; the only recheck is a
    /// real start there, which stops and restarts the source tile. Twelve hours allow that at most twice a
    /// day per empty account and still span the eight hours between the two attempts above. A real answer
    /// on the account (`observe`) clears the proof at once, so a used account never waits for it.
    static let lifetime: TimeInterval = 12 * 60 * 60

    /// `key`: the store of these marks; the subscription refusals keep theirs apart (`CockpitAccountUsability`).
    static func refusedAt(
        _ account: AccountID, now: Date = Date(), defaults: UserDefaults = .cockpit, key: String = Self.key,
    ) -> Date? {
        let entry = stored(defaults, key: key)[account.rawValue.uuidString]
        guard let refused = entry?[Field.refused], refused.addingTimeInterval(lifetime) > now,
              entry?[Field.worked].map({ $0 < refused }) ?? true else { return nil }
        return refused
    }

    /// The reads of one activity pass; each was taken while its tile was bound to `target.accountID`. Only an
    /// account billed per use is read by `accountOutOfCredit`, so a subscription gets no marks, and what one
    /// got before (answer marks until 4.11.2026) goes with its next read.
    static func observe(
        _ reads: [(ClaudeActivityMonitor.Target, ClaudeTranscript)], defaults: UserDefaults = .cockpit,
    ) {
        for (target, transcript) in reads {
            guard let account = target.accountID else { continue }
            guard target.billsPerUse else {
                forget(account, defaults: defaults)
                continue
            }
            observe(
                account: account, refusedAt: transcript.creditRefused ? transcript.creditRefusedAt : nil,
                workedAt: transcript.lastWorkAt, since: target.processStart, defaults: defaults,
            )
        }
    }

    /// Only what this process wrote counts: a resumed conversation still shows an older refusal or answer,
    /// possibly from another account. Without a known process start every dated record counts.
    static func observe(
        account: AccountID, refusedAt: Date?, workedAt: Date?, since start: Date?, now: Date = Date(),
        defaults: UserDefaults = .cockpit, key: String = Self.key,
    ) {
        func own(_ date: Date?) -> Date? {
            guard let date, start.map({ date >= $0 }) ?? true else { return nil }
            return min(date, now)
        }
        // The newest refusal and the newest answer are both kept, so the verdict does not depend on which
        // tile on the account was read first, and an older refusal read later cannot come back (review P2).
        // A clock set back leaves marks in the future; capped at now, a newer answer clears them again (L1).
        // It writes once per new answer per account and pass, not per read; no I/O beyond the defaults cache.
        // Ceiling: a read-modify-write of one dictionary, atomic within the MainActor but not between two
        // Cockpit processes with the same defaults (installed app and a candidate). The later writer wins;
        // the cost is one extra attempt or an account skipped until its lifetime ends (`CONTEXT.md`).
        let before = stored(defaults, key: key)
        var entries = before
        let id = account.rawValue.uuidString
        var entry = (entries[id] ?? [:]).mapValues { min($0, now) }
        for (field, date) in [(Field.refused, own(refusedAt)), (Field.worked, own(workedAt))] {
            if let date, entry[field].map({ $0 < date }) ?? true {
                entry[field] = date
            }
        }
        entries[id] = entry
        // Marks past the lifetime decide nothing any more: an older answer never outweighs a live refusal.
        let live = entries.compactMapValues { marks -> [String: Date]? in
            let kept = marks.filter { $0.value.addingTimeInterval(lifetime) > now }
            return kept.isEmpty ? nil : kept
        }
        guard live != before else { return }
        defaults.set(live, forKey: key)
    }

    static func forget(_ account: AccountID, defaults: UserDefaults = .cockpit, key: String = Self.key) {
        var entries = stored(defaults, key: key)
        guard entries.removeValue(forKey: account.rawValue.uuidString) != nil else { return }
        defaults.set(entries, forKey: key)
    }

    private enum Field {
        static let refused = "refused"
        static let worked = "worked"
    }

    private static func stored(_ defaults: UserDefaults, key: String) -> [String: [String: Date]] {
        defaults.dictionary(forKey: key) as? [String: [String: Date]] ?? [:]
    }
}
