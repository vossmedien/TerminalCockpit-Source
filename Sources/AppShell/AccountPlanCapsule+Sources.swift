import AccountFeature
import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import OpenCodeAdapter
import UsageFeature

/// Where each provider's facts come from: Claude's `auth status` (`subscriptionType`,
/// `loginExpiresAt`) and `/usage` windows, Codex' account (`planType`) and rate limits, OpenCode's
/// usage report. Only what the app already reads; nothing here fetches.
@MainActor
extension AccountPlanFacts {
    static func codex(
        _ profile: ManagedAccountProfile, usage: AccountUsageSnapshot?, now: Date = Date(),
        expiries: AccountSubscriptionExpiryStore = .shared,
    ) -> AccountPlanFacts {
        var facts = AccountPlanFacts(
            provider: .codex, rawPlan: usage?.plan, nextResetAt: nextReset(usage, now: now),
            subscriptionEndsAt: expiries.end(for: profile.id),
        )
        switch profile.status {
        case let .signedIn(identity):
            facts.rawPlan = identity.plan ?? usage?.plan
        case .providerManaged:
            facts.provider = .api
        case .reauthenticationRequired, .unavailable:
            break
        }
        return facts
    }

    static func claude(
        _ account: ClaudeAccount, status: ClaudeAuthStatus?, usage: ClaudeUsageSnapshot?, now: Date = Date(),
        expiries: AccountSubscriptionExpiryStore = .shared,
    ) -> AccountPlanFacts {
        guard !account.isAPI else {
            return AccountPlanFacts(provider: .api, subscriptionEndsAt: expiries.end(for: account.id))
        }
        return AccountPlanFacts(
            provider: .claude, rawPlan: status?.subscriptionType, loginExpiresAt: status?.loginExpiresAt,
            nextResetAt: nextReset([usage?.fiveHour?.resetsAt, usage?.sevenDay?.resetsAt], now: now),
            subscriptionEndsAt: expiries.end(for: account.id),
        )
    }

    static func openCode(
        _ id: AccountID, usage: AccountUsageSnapshot?, now: Date = Date(),
        expiries: AccountSubscriptionExpiryStore = .shared,
    ) -> AccountPlanFacts {
        AccountPlanFacts(
            provider: .openCode, rawPlan: usage?.plan, nextResetAt: nextReset(usage, now: now),
            subscriptionEndsAt: expiries.end(for: id),
        )
    }

    static func antigravity(
        _ id: AccountID, usage: AccountUsageSnapshot?, now: Date = Date(),
        expiries: AccountSubscriptionExpiryStore = .shared,
    ) -> AccountPlanFacts {
        AccountPlanFacts(
            provider: .antigravity, rawPlan: usage?.plan ?? "Antigravity", nextResetAt: nextReset(usage, now: now),
            subscriptionEndsAt: expiries.end(for: id),
        )
    }

    /// The plan limits' resets (primary, secondary and plan-level extras such as OpenCode's month);
    /// a model's own week is not the account's reset.
    static func nextReset(_ usage: AccountUsageSnapshot?, now: Date) -> Date? {
        guard let usage else { return nil }
        let extras = usage.extraWindows.filter(\.countsAsPlanLimit).map(\.window.resetsAt)
        return nextReset([usage.primary?.resetsAt, usage.secondary?.resetsAt] + extras, now: now)
    }

    /// The live facts of the Claude account card from the shared controllers.
    static func claude(_ account: ClaudeAccount, now: Date = Date()) -> AccountPlanFacts {
        claude(
            account, status: ClaudeAccountsController.shared.statuses[account.id],
            usage: CockpitUsageBridge.shared.claude[account.id.rawValue.uuidString], now: now,
        )
    }

    /// The live facts of a Codex or OpenCode card from the shared usage controller.
    static func usage(_ id: AccountID) -> AccountUsageSnapshot? {
        CockpitUsageBridge.shared.controller?.state(for: id)?.snapshot
    }

    /// The usage overview's card knows only the account and its report: Claude and OpenCode by their
    /// stores, Codex by its profile (a provider-managed one, DeepSeek or xAI, is API). Every other
    /// overview row is an API source (ElevenLabs, Soniox, OpenAI API); until the profiles are known,
    /// a report with a credit balance is the only hint.
    static func overview(
        _ id: AccountID, usage: AccountUsageSnapshot?, now: Date = Date(),
        profiles: AccountPlanDirectory.Profiles? = AccountPlanDirectory.codexProfiles,
    ) -> AccountPlanFacts {
        if let claude = ClaudeAccountsController.shared.account(id) {
            return Self.claude(claude, now: now)
        }
        if OpenCodeAccountStore.isOpenCodeAccount(id) {
            return openCode(id, usage: usage, now: now)
        }
        if AntigravitySessionSupport.isAntigravityAccount(id) {
            return antigravity(id, usage: usage, now: now)
        }
        if let profile = profiles?[id] {
            return codex(profile, usage: usage, now: now)
        }
        let isAPI = profiles != nil || usage?.creditBalance != nil
        return AccountPlanFacts(
            provider: isAPI ? .api : .codex, rawPlan: usage?.plan, nextResetAt: nextReset(usage, now: now),
            subscriptionEndsAt: AccountSubscriptionExpiryStore.shared.end(for: id),
        )
    }
}
