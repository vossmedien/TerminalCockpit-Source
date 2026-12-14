import AccountFeature
import ClaudeCLIAdapter
import CoreDomain
import Foundation

extension AccountInfoAdapters {
    /// A Claude subscription: `claude auth status --json` for plan, tier, organization and login end,
    /// Claude's usage read (`get_usage`, else `/usage`) for the windows. Neither carries money.
    static func claudeSubscription(
        id: AccountID, alias: String, status: ClaudeAuthStatus?, usage: ClaudeUsageSnapshot?, now: Date,
    ) -> AccountInfoSnapshot {
        var info = AccountInfoSnapshot(
            accountID: id.rawValue.uuidString.lowercased(), alias: alias, provider: .claude, capturedAt: now,
        )
        if let status {
            info.sources.append("claude auth status --json")
            info.plan = status.subscriptionType
            info.planTier = status.planTier
            info.organizationName = status.orgName
            info.organizationID = status.orgId
            info.email = status.email
            info.authMethod = status.authMethod
            info.apiProvider = status.apiProvider
            info.loginExpiresAt = status.loginExpiresAt
            if !status.loggedIn {
                info.lacks(.plan, "Nicht angemeldet.")
            }
            if status.loginExpiresAt == nil {
                info.lacks(.loginExpiry, "Claude meldet für diese Anmeldung kein Ende.")
            }
            if status.orgName == nil {
                info.lacks(.organization, "Claude meldet keine Organisation.")
            }
        } else {
            for field in [AccountInfoSnapshot.Field.plan, .organization, .loginExpiry] {
                info.lacks(field, "claude auth status ist noch nicht gelesen oder nicht lesbar.")
            }
        }
        if let usage {
            info.sources.append("Claude · get_usage bzw. /usage")
            info.usageFetchedAt = usage.capturedAt
            info.windows = claudeWindows(usage, now: now)
        } else {
            info.lacks(.windows, "Noch keine Claude-Nutzung gelesen.")
        }
        info.lacks(.balance, "Ein Claude-Abo meldet kein Guthaben.")
        return finished(info)
    }

    /// The plan's five hours and week bind the account; a model's own week is shown beside them.
    static func claudeWindows(_ usage: ClaudeUsageSnapshot, now: Date) -> [AccountInfoSnapshot.Window] {
        let plan = [("5 h", 300, usage.fiveHour), ("Woche", 10080, usage.sevenDay)].compactMap { item in
            item.2.map { (item.0, item.1, $0, true) }
        }
        let models = usage.modelWeeks.sorted { $0.key < $1.key }.map {
            ("Woche (\($0.key))", 10080, $0.value, false)
        }
        return (plan + models).compactMap { label, minutes, window, binds in
            // A window past its reset says nothing about now until Claude reports again.
            guard window.applies(at: now) else { return nil }
            return .init(
                label: label, usedPercent: window.usedPercent, windowMinutes: minutes,
                resetsAt: window.resetsAt, countsAsPlanLimit: binds,
            )
        }
    }

    /// A Claude API account. Balance, costs and rate limits of an organization come only from the
    /// Admin API with an admin key, which the Cockpit does not keep; the stored inference key is never
    /// used for a request here. What is known: key presence, workspace and the cost Claude Code itself
    /// reported for the latest session on this account.
    static func claudeAPI(
        id: AccountID, alias: String, keyState: ClaudeAPIKeyState?, workspaceID: String?,
        latestSessionCost: ClaudeAPICostSnapshot?, now: Date,
    ) -> AccountInfoSnapshot {
        var info = AccountInfoSnapshot(
            accountID: id.rawValue.uuidString.lowercased(), alias: alias, provider: .claudeAPI, capturedAt: now,
        )
        info.authMethod = "api-key"
        info.workspaceID = workspaceID.flatMap { $0.isEmpty ? nil : $0 }
        info.keyState = switch keyState {
        case .stored: "stored"
        case .missing: "missing"
        case .unavailable: "unavailable"
        case nil: nil
        }
        let adminOnly = "Nur über die Admin-API mit Admin-Schlüssel; im Cockpit ist keiner hinterlegt."
        info.lacks(.plan, adminOnly)
        info.lacks(.organization, adminOnly)
        info.lacks(.windows, adminOnly)
        info.lacks(.loginExpiry, "Ein API-Schlüssel hat kein gemeldetes Ablaufdatum.")
        if let cost = latestSessionCost, cost.accountID == id.rawValue {
            info.sources.append("Claude Code · Kosten der letzten Sitzung (lokal gemeldet)")
            info.usageFetchedAt = cost.capturedAt
            info.balances = [.init(kind: .sessionCost, currency: "USD", total: cost.totalUSD)]
        }
        info.lacks(.balance, adminOnly)
        return finished(info)
    }
}
