import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

/// The Claude subscription account the Claude coordinator runs on. An explicit choice through the
/// runtime switch or the orchestration settings wins; without one (or when it is gone or an API key),
/// the coordinator takes the subscription account with the most quota left, as automatic Claude
/// workers do. An explicit choice whose 429 is still fresh, or whose quota is confirmed used up (TC#151),
/// yields for that time to the automatic choice among the other accounts (TC#94: kept on an exhausted
/// account outside any usable fallback group, the coordinator failed every five minutes for hours);
/// with no other account left it stays, backs off and the quota switch says so.
/// There is no fallback to the local `~/.claude`; API keys are never chosen automatically.
/// An explicitly kept "Claude (lokal)" entry is a valid choice and then runs without `CLAUDE_CONFIG_DIR`.
@MainActor
public enum ClaudeCoordinatorAccount {
    static let storageKey = "cockpit.orchestrator.claude-account"
    /// The last automatic choice, so only a change is logged and not every read.
    private static var loggedAutomatic: AccountID?

    static var selected: AccountID? {
        get {
            UserDefaults.cockpit.string(forKey: storageKey).flatMap(UUID.init(uuidString:)).map(AccountID.init)
        }
        set { UserDefaults.cockpit.set(newValue?.rawValue.uuidString, forKey: storageKey) }
    }

    /// The explicitly selected account when it is still listed and not an API profile, else the
    /// automatic subscription choice; nil only when no subscription account has quota left.
    static var account: ClaudeAccount? {
        let accounts = ClaudeAccountsController.shared.accounts
        let usage = CockpitUsageBridge.shared.claude
        let limited = CockpitCoordinatorQuotaSwitch.cooling(CockpitCoordinatorQuotaSwitch.limited, now: Date())
        // A saved subscription whose sign-in ended, expired or cannot be read keeps its usage window; it is no
        // automatic target (TC#98: the shared login state, not `loggedIn` alone). Unchecked stays choosable.
        let claude = ClaudeAccountsController.shared
        let signedOut = Set(accounts.map(\.id).filter { claude.loginState($0).map { !$0.isUsable } == true })
        let blocked = Set(CockpitAccountWorkReserve.shared.blocked.keys).union(limited).union(signedOut)
        // A confirmed used-up explicit choice yields like one with a fresh 429 (TC#151: the coordinator stood
        // still on an exhausted account because only a 429 moved it, and Claude's limit is not always one).
        let used = exhausted(accounts, blocked: Set(CockpitAccountWorkReserve.shared.blocked.keys)) {
            freshRemaining(usage[$0.id.rawValue.uuidString])
        }
        let choice = resolve(selected: selected, accounts: accounts, limited: limited.union(used)) {
            CockpitRootView.claudeWorkerAccount(accounts, blocked: blocked, preferred: []) {
                CockpitRootView.claudeRemaining(usage[$0.id.rawValue.uuidString], model: "")
            }
        }
        guard let choice else { return nil }
        if !choice.automatic {
            loggedAutomatic = nil
        } else if loggedAutomatic != choice.account.id {
            loggedAutomatic = choice.account.id
            let alias = choice.account.alias, id = choice.account.id.rawValue.uuidString
            CockpitOrchestrationLog.logger.notice(
                // swiftlint:disable:next line_length
                "claude coordinator account chosen automatically (most quota left; no explicit choice or it answered 429): \(alias, privacy: .public) \(id, privacy: .public)",
            )
        }
        return choice.account
    }

    /// The user's own still valid choice, without the automatic fallback.
    static var explicitAccount: ClaudeAccount? {
        resolve(selected: selected, accounts: ClaudeAccountsController.shared.accounts) { nil }?.account
    }

    /// Explicit valid choice first unless its 429 is fresh (`limited`); otherwise the automatic ranking,
    /// which never returns an API key or a limited account. A limited explicit choice without any other
    /// account with quota stays, so the controller's backoff, not a blind switch, decides the next try.
    nonisolated static func resolve(
        selected: AccountID?, accounts: [ClaudeAccount], limited: Set<AccountID> = [],
        automatic: () -> AccountID?,
    ) -> (account: ClaudeAccount, automatic: Bool)? {
        let explicit = selected.flatMap { id in accounts.first { $0.id == id && !$0.isAPI } }
        if let explicit, !limited.contains(explicit.id) {
            return (explicit, false)
        }
        guard let id = automatic(), !limited.contains(id),
              let chosen = accounts.first(where: { $0.id == id }), !chosen.isAPI else {
            return explicit.map { ($0, false) }
        }
        return (chosen, true)
    }

    /// Accounts whose quota is confirmed used up: held at their work reserve, or a fresh `/usage` reading at
    /// or below their own reserve. Missing or stale usage is no evidence and keeps an account.
    nonisolated static func exhausted(
        _ accounts: [ClaudeAccount], blocked: Set<AccountID>, remaining: (ClaudeAccount) -> Double?,
    ) -> Set<AccountID> {
        Set(accounts.filter { account in
            blocked.contains(account.id)
                || remaining(account).map { $0 <= Double(account.workReservePercent ?? 0) } == true
        }.map(\.id))
    }

    /// The account's rest from a reading no older than the group switch accepts as evidence.
    private static func freshRemaining(_ usage: ClaudeUsageSnapshot?, now: Date = Date()) -> Double? {
        guard let usage, now.timeIntervalSince(usage.capturedAt) <= CockpitGroupSwitchEpisodes.claudeUsageFreshness
        else { return nil }
        return CockpitRootView.claudeRemaining(usage, model: "", now: now)
    }

    /// The configuration directory for the next coordinator run; nil means the explicitly kept local login.
    public static func configurationDirectory() throws -> URL? {
        guard let account else { throw OrchestrationError.claudeAccountMissing }
        return ClaudeAccountsController.shared.configurationDirectory(for: account.id)
    }

    /// Why an agent message cannot reach the coordinator now. A Claude coordinator without any usable
    /// subscription account would fail in `configurationDirectory()`; say so before the claim.
    static func orchestratorMessageBlocker(_ controller: OrchestrationController) -> String? {
        let settings = controller.state.settings
        return ExternalSessionNote.orchestratorBlocker(
            enabled: settings.enabled, workAllowed: controller.workAllowed(),
            account: settings.orchestratorAccountID?.rawValue.uuidString, thread: controller.coordinatorMessageThread,
            claudeAccountMissing: settings.modelStrategy.selection?.effectiveProvider == .claudeCode && account == nil,
        )
    }
}
