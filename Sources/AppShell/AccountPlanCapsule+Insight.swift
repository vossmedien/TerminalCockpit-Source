import AccountFeature
import CoreDomain
import Foundation
import OpenCodeAdapter
import SessionInsightFeature

/// `cockpit_accounts` lists the same plan, login end, next reset and subscription end as the cards.
extension AccountPlanFacts {
    func applied(to entry: AccountInsightEntry) -> AccountInsightEntry {
        var entry = entry
        entry.plan = plan
        entry.loginExpiresAt = loginExpiresAt
        entry.nextResetAt = nextResetAt
        entry.subscriptionEndsAt = subscriptionEndsAt
        return entry
    }
}

/// The Codex profiles the window last published, for views that know an account only by its id
/// (the usage overview). Nil until the first publish.
@MainActor
enum AccountPlanDirectory {
    typealias Profiles = [AccountID: ManagedAccountProfile]
    static var codexProfiles: Profiles?
}

extension CockpitRootView {
    /// Adds each account's card facts to its published row; rows of unknown accounts stay as they are.
    func withPlanFacts(_ entries: [AccountInsightEntry], now: Date) -> [AccountInsightEntry] {
        AccountPlanDirectory.codexProfiles = Dictionary(
            accountController.accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first },
        )
        var facts: [String: AccountPlanFacts] = [:]
        for profile in accountController.accounts {
            facts[Self.planKey(profile.id)] = .codex(
                profile, usage: usageController.state(for: profile.id)?.snapshot, now: now,
            )
        }
        for account in ClaudeAccountsController.shared.accounts {
            facts[Self.planKey(account.id)] = .claude(account, now: now)
        }
        for account in OpenCodeAccountStore.load() {
            facts[Self.planKey(account.id)] = .openCode(
                account.id, usage: usageController.state(for: account.id)?.snapshot, now: now,
            )
        }
        return entries.map { entry in facts[entry.id].map { $0.applied(to: entry) } ?? entry }
    }

    private static func planKey(_ id: AccountID) -> String {
        id.rawValue.uuidString.lowercased()
    }
}
