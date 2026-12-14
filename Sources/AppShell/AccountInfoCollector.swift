import AntigravityAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import OpenCodeAdapter

/// Every account's `AccountInfoSnapshot` from the state the app already holds: profiles and their
/// usage reads, the Claude accounts' last `auth status`, key presence and reported session costs.
/// Nothing here starts a read; the existing monitors keep these values current (ADR 0069).
extension CockpitRootView {
    func accountInfoSnapshots(now: Date = Date()) -> [AccountInfoSnapshot] {
        let codex = accountController.accounts.map { profile in
            AccountInfoAdapters.codex(
                profile: profile, usage: usageController.state(for: profile.id), now: now,
            )
        }
        let claudeAccounts = ClaudeAccountsController.shared
        let claude = claudeAccounts.accounts.map { account in
            account.isAPI
                ? AccountInfoAdapters.claudeAPI(
                    id: account.id, alias: account.alias, keyState: claudeAccounts.apiKeyStates[account.id],
                    workspaceID: account.workspaceID,
                    latestSessionCost: CockpitUsageBridge.shared.claudeAPICosts[account.id.rawValue], now: now,
                )
                : AccountInfoAdapters.claudeSubscription(
                    id: account.id, alias: account.alias, status: claudeAccounts.statuses[account.id],
                    usage: CockpitUsageBridge.shared.claude[account.id.rawValue.uuidString], now: now,
                )
        }
        let openCode = OpenCodeAccountStore.load().map { account in
            AccountInfoAdapters.openCode(
                id: account.id, alias: account.alias, usage: usageController.state(for: account.id),
                freeLimitUntil: AccountInfoAdapters.openCodeFreeLimitUntil(account.id, now: now), now: now,
            )
        }
        let antigravity = AntigravityAccountsController.shared.accounts.map { account in
            AccountInfoAdapters.antigravity(
                id: account.id, alias: account.alias, usage: usageController.state(for: account.id), now: now,
            )
        }
        return codex + claude + openCode + antigravity
    }

    /// Writes the agent export beside the session snapshot for `cockpit_accounts`, when it changed or
    /// the last write is older than `AccountInfoPublisher.rewriteInterval`.
    func publishAccountInfo(now: Date = Date()) async {
        let snapshots = accountInfoSnapshots(now: now).map(\.agentExport)
        guard AccountInfoPublisher.shouldWrite(snapshots, now: now) else { return }
        if await AccountInfoPublisher.writeDetached(snapshots, writtenAt: now) {
            AccountInfoPublisher.recordWrite(snapshots, at: now)
        }
    }
}
