import CoreDomain
import Foundation
import Synchronization

/// The bounded window in which one account's free model counts as limited. A limit or 429 starts it;
/// after it the next start prefers the free model again without any user action (user rule
/// 1.11.2026). The window is persisted per account, so a restart and a second account keep their own
/// honest state instead of one account's limit rerouting another.
enum OpenCodeFreeLimitState {
    /// The provider's free window is not exposed; one hour is the shortest honest retry interval.
    static let window: TimeInterval = 60 * 60

    /// OpenCode accounts whose last turn hit a limit, with the same window. The next automatic start
    /// takes the other account instead of the limited one (ADR 0057 point 8); never another provider.
    static let accountsKey = "cockpit.opencode.limited-accounts"

    static func isLimited(
        account: AccountID, now: Date = Date(), defaults: UserDefaults = .cockpit,
    ) -> Bool {
        limitedAccounts(now: now, defaults: defaults).contains(account.rawValue.uuidString)
    }

    static func limitedAccounts(now: Date = Date(), defaults: UserDefaults = .cockpit) -> Set<String> {
        guard let stored = defaults.dictionary(forKey: accountsKey) as? [String: Date] else { return [] }
        let current = stored.filter { $0.value > now }
        if current.count != stored.count {
            defaults.set(current, forKey: accountsKey)
        }
        return Set(current.keys)
    }

    static func noteLimit(account: AccountID, now: Date = Date(), defaults: UserDefaults = .cockpit) {
        var stored = defaults.dictionary(forKey: accountsKey) as? [String: Date] ?? [:]
        stored[account.rawValue.uuidString] = now.addingTimeInterval(window)
        defaults.set(stored, forKey: accountsKey)
    }

    static func clear(account: AccountID, defaults: UserDefaults = .cockpit) {
        var stored = defaults.dictionary(forKey: accountsKey) as? [String: Date] ?? [:]
        stored[account.rawValue.uuidString] = nil
        defaults.set(stored, forKey: accountsKey)
    }

    /// An OpenCode error that names a provider limit moves this account's next start to the Go model.
    /// The strings are the provider's real error texts observed in the lab (1.11.2026):
    /// `AI.Error: Free usage limit reached.` and `AI.Error: Go usage limit exceeded`.
    static func note(
        ifLimitIn message: String, account: AccountID, now: Date = Date(), defaults: UserDefaults = .cockpit,
    ) {
        guard isLimit(message) else { return }
        noteLimit(account: account, now: now, defaults: defaults)
    }

    static func isLimit(_ message: String) -> Bool {
        let text = message.lowercased()
        return text.contains("429")
            || text.contains("usage limit")
            || text.contains("free usage")
            || text.contains("limit reached")
            || text.contains("limit exceeded")
            || text.contains("quotaexceeded")
            || text.contains("quota exceeded")
    }
}

/// The last OpenCode model route: the chosen model and why it runs. The tile shows it right under the
/// launch line; the same reason is in the start log. Never a silent route change.
enum OpenCodeWorkerRouteNotice {
    /// The start rule records the route while it plans a worker; a tile reads it while it is built.
    /// The two do not share an actor, so the lock is the isolation: no unsafe global state (review W6).
    private static let route = Mutex<OpenCodeWorkerChoice?>(nil)

    static func record(_ choice: OpenCodeWorkerChoice) {
        route.withLock { $0 = choice }
    }

    static func line(for model: String) -> String? {
        guard let last = route.withLock({ $0 }), last.model == model else { return nil }
        return "Modellroute: \(last.model) — \(last.reason)"
    }
}
