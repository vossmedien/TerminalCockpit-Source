import AccountFeature
import CodexAPI
import CoreDomain
import Foundation
import UsageFeature

/// One adapter per provider: each maps what the existing read-only readers already returned into an
/// `AccountInfoSnapshot` (ADR 0069). No adapter sends a request, holds a key or reads a keychain item.
enum AccountInfoAdapters {
    /// A Codex profile: ChatGPT subscription (`account/read`, `account/rateLimits/read`), or a profile
    /// whose usage comes from DeepSeek's `/user/balance` or xAI's management billing.
    static func codex(
        profile: ManagedAccountProfile, usage: AccountUsageState?, now: Date,
    ) -> AccountInfoSnapshot {
        let provider: AccountInfoSnapshot.Provider = switch profile.usageProvider ?? .codex {
        case .codex: .codex
        case .deepseek: .deepseek
        case .xai: .xai
        }
        var info = AccountInfoSnapshot(
            accountID: profile.id.rawValue.uuidString.lowercased(), alias: profile.alias, provider: provider,
            capturedAt: now,
        )
        switch profile.status {
        case let .signedIn(identity):
            info.authMethod = identity.authenticationType
            info.email = identity.email
            info.plan = identity.plan
            info.providerAccountID = identity.providerAccountID
        case .providerManaged:
            info.authMethod = "provider"
        case let .reauthenticationRequired(message), let .unavailable(message):
            info.lacks(.plan, message)
        }
        applyUsage(usage, to: &info, now: now)
        switch provider {
        case .codex:
            info.lacks(.loginExpiry, "Codex meldet kein Ende der Anmeldung.")
            info.lacks(.organization, "Codex nennt höchstens die Konto-ID, keinen Organisationsnamen.")
        case .deepseek:
            info.lacks(.plan, "DeepSeek rechnet per Guthaben ab und kennt keinen Plan.")
            info.lacks(.windows, "DeepSeek meldet keine Ratenfenster.")
        case .xai:
            info.lacks(.plan, "xAI meldet keinen Plan.")
            info.lacks(.windows, "xAI meldet keine Ratenfenster.")
        case .claude, .claudeAPI, .opencode, .antigravity:
            break
        }
        return finished(info)
    }

    /// An OpenCode account with its two routes apart (TC#29): the Go allowance from the console status
    /// of its isolated profile, every window labelled „Go · …“, and the free route's hold. The provider
    /// reports no free stand; only the hold the register applies after an observed limit
    /// (`OpenCodeFreeLimitState`) is a fact, shown as the window „Free“ that binds the free models only.
    static func openCode(
        id: AccountID, alias: String, usage: AccountUsageState?, freeLimitUntil: Date? = nil, now: Date,
    ) -> AccountInfoSnapshot {
        var info = AccountInfoSnapshot(
            accountID: id.rawValue.uuidString.lowercased(), alias: alias, provider: .opencode, capturedAt: now,
        )
        applyUsage(usage, to: &info, now: now)
        info.windows = info.windows.map {
            .init(
                label: "Go · \($0.label)", usedPercent: $0.usedPercent, windowMinutes: $0.windowMinutes,
                resetsAt: $0.resetsAt, countsAsPlanLimit: $0.countsAsPlanLimit,
            )
        }
        if let freeLimitUntil, freeLimitUntil > now {
            info.windows.append(.init(
                label: "Free", usedPercent: 100, windowMinutes: Int(OpenCodeFreeLimitState.window / 60),
                resetsAt: freeLimitUntil, countsAsPlanLimit: false,
            ))
            info.sources.append(openCodeFreeLimitSource)
        } else {
            info.sources.append(openCodeFreeOpenSource)
        }
        info.lacks(.organization, "OpenCode meldet keine Organisation.")
        info.lacks(.loginExpiry, "OpenCode meldet kein Ende der Anmeldung.")
        if info.balances.isEmpty {
            info.lacks(.balance, "OpenCode meldet kein Guthaben, nur das Go-Kontingent.")
        }
        return finished(info)
    }

    static func antigravity(
        id: AccountID, alias: String, usage: AccountUsageState?, now: Date,
    ) -> AccountInfoSnapshot {
        var info = AccountInfoSnapshot(
            accountID: id.rawValue.uuidString.lowercased(), alias: alias, provider: .antigravity, capturedAt: now,
        )
        applyUsage(usage, to: &info, now: now)
        info.lacks(.organization, "Antigravity CLI meldet keine Organisation.")
        info.lacks(.loginExpiry, "Antigravity CLI meldet kein Ende der Anmeldung.")
        info.lacks(.balance, "Antigravity CLI meldet Kontingentfenster statt Guthaben.")
        return finished(info)
    }

    /// The Cockpit holds the free models after any provider limit a turn hit (`OpenCodeFreeLimitState`
    /// does not tell a free limit from a Go one or a 429); the Go stand stays the console's meters.
    static let openCodeFreeLimitSource = "OpenCode · Free-Route · nach einem Anbieterlimit im letzten Turn "
        + "bis zum Fensterende gesperrt (Limitart nicht unterschieden)"
    static let openCodeFreeOpenSource = "OpenCode · Free-Kontingent · kein Limit beobachtet; "
        + "der Anbieter meldet keinen Stand"

    /// The end of the account's observed free limit, as `OpenCodeFreeLimitState` stores it; nil once over.
    static func openCodeFreeLimitUntil(_ id: AccountID, now: Date, defaults: UserDefaults = .cockpit) -> Date? {
        let stored = defaults.dictionary(forKey: OpenCodeFreeLimitState.accountsKey) as? [String: Date]
        return stored?[id.rawValue.uuidString].flatMap { $0 > now ? $0 : nil }
    }

    /// The facts every usage reader shares: windows, credits, balances and the provider's flags.
    static func applyUsage(_ state: AccountUsageState?, to info: inout AccountInfoSnapshot, now: Date) {
        guard let usage = state?.snapshot else {
            // A refused key names itself (the readers' fixed texts); an outage stays a category, since
            // its message can carry the provider's own error text verbatim.
            let reason = switch state {
            case let .authRequired(message): message
            case .unavailable: "Anbieter derzeit nicht erreichbar."
            case .loading, .fresh, .stale, nil: "Noch keine Nutzungsdaten gelesen."
            }
            info.lacks(.windows, reason)
            info.lacks(.balance, reason)
            return
        }
        if case .stale = state {
            info.usageStale = true
        } else {
            info.usageStale = false
        }
        info.usageFetchedAt = usage.fetchedAt
        info.sources.append(usage.source)
        if info.plan == nil {
            info.plan = usage.plan
        }
        if info.providerAccountID == nil {
            info.providerAccountID = usage.providerAccountID
        }
        info.windows = windows(usage, now: now)
        info.credits = usage.codexCredits.map {
            .init(hasCredits: $0.hasCredits, unlimited: $0.unlimited, balance: $0.balance)
        }
        info.spendControlReached = usage.spendControlReached
        info.ordinaryUsageAllowed = usage.ordinaryUsageAllowed
        info.rateLimitReachedType = usage.rateLimitReachedType
        guard let balance = usage.creditBalance else { return }
        guard balance.isQueryable else {
            info.lacks(.balance, usage.source)
            return
        }
        info.balanceAvailable = balance.isAvailable
        info.balances = balances(balance)
    }

    /// The plan's two windows and the provider's further ones, as long as they still apply.
    static func windows(_ usage: AccountUsageSnapshot, now: Date) -> [AccountInfoSnapshot.Window] {
        let plan = [usage.primary, usage.secondary].compactMap(\.self).map { ($0, nil as String?, true) }
        let extra = usage.extraWindows.map { ($0.window, Optional($0.label), $0.countsAsPlanLimit) }
        return (plan + extra).compactMap { window, label, binds in
            // A window past its reset says nothing about now until the provider answers again.
            guard window.resetsAt.map({ $0 > now }) ?? true else { return nil }
            return AccountInfoSnapshot.Window(
                label: label ?? windowLabel(minutes: window.durationMinutes), usedPercent: window.usedPercent,
                windowMinutes: window.durationMinutes, resetsAt: window.resetsAt, countsAsPlanLimit: binds,
            )
        }
    }

    /// The reported amounts by what they mean: left, spent this month or confirmed by the user.
    static func balances(_ balance: AccountCreditBalance) -> [AccountInfoSnapshot.Balance] {
        balance.amounts.map { amount in
            let kind: AccountInfoSnapshot.Balance.Kind
            let confirmed: Date?
            switch balance.provenance {
            case let .manuallyConfirmed(at): (kind, confirmed) = (.manual, at)
            case .providerReported: (kind, confirmed) = (balance.isSpend ? .spend : .prepaid, nil)
            }
            return .init(
                kind: kind, currency: amount.currency, total: amount.total,
                granted: balance.hasFundingBreakdown ? amount.granted : nil,
                toppedUp: balance.hasFundingBreakdown ? amount.toppedUp : nil, confirmedAt: confirmed,
            )
        }
    }

    /// "5 h", "Woche" or the minutes; the providers name the plan's two windows only by duration.
    static func windowLabel(minutes: Int?) -> String {
        switch minutes {
        case 300: "5 h"
        case 10080: "Woche"
        case let .some(value) where value % 1440 == 0: "\(value / 1440) Tage"
        case let .some(value) where value % 60 == 0: "\(value / 60) h"
        case let .some(value): "\(value) min"
        case nil: "Fenster"
        }
    }

    /// Fields with a value lose a stale reason; the subscription end has no source anywhere.
    static func finished(_ info: AccountInfoSnapshot) -> AccountInfoSnapshot {
        var info = info
        let present: [AccountInfoSnapshot.Field: Bool] = [
            .plan: info.plan != nil, .organization: info.organizationName != nil,
            .loginExpiry: info.loginExpiresAt != nil, .windows: !info.windows.isEmpty,
            // A session's cost is money spent, never a balance left.
            .credits: info.credits != nil, .balance: info.balances.contains { $0.kind != .sessionCost },
        ]
        for (field, has) in present where has {
            info.missing[field.rawValue] = nil
        }
        if info.subscriptionEndsAt == nil {
            info.lacks(.subscriptionEnd, "Kein Anbieter meldet das Abo-Ende; nur manuell pflegbar.")
        }
        return info
    }
}
