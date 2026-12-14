import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    /// Claude's model and effort when a switch names none.
    static let bulkClaudeModel = ClaudeModelCatalog.defaultModel
    static let bulkClaudeEffort = "medium"

    /// `laufzeit_wechseln` (or the older `account_wechseln`) may name a Claude account: the tile then continues in
    /// Claude Code, like
    /// the manual handoff, without a dialog. Codex accounts keep the native thread transfer.
    func claudeControlAccount(_ reference: String?) -> ClaudeAccount? {
        let name = reference?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let accounts = ClaudeAccountsController.shared.accounts
        if ["claude", "claude code"].contains(name), accounts.count == 1 {
            return accounts.first
        }
        let matches = accounts.filter {
            $0.id.rawValue.uuidString.lowercased() == name || $0.alias.lowercased() == name
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// Unknown or Codex model names fall back to Opus 5.5 instead of failing the switch.
    static func claudeControlSelection(
        _ action: OrchestratorAction, catalog: ModelCatalogState? = nil,
    ) -> (model: String, effort: String) {
        let model = action.model.flatMap { model in
            ClaudeModelCatalog.contains(model, state: catalog) ? model : nil
        } ?? Self.bulkClaudeModel
        let effort = action.reasoning.flatMap { effort in
            ClaudeCoordinatorModelControls.efforts.contains(effort) ? effort : nil
        } ?? Self.bulkClaudeEffort
        return (model, effort)
    }

    func handNativeSessionToClaude(
        _ session: WorkspaceSession, reference: ProjectSessionReference, account: ClaudeAccount,
        action: OrchestratorAction,
    ) async throws -> String {
        let selection = Self.claudeControlSelection(action)
        try await handTileToClaude(
            session, reference: reference, accountID: account.id, policy: .interruptActiveTurn,
            model: selection.model, effort: selection.effort,
        )
        guard let updated = workspaceSessions.first(where: { $0.id == session.id }), updated.isClaudeSession else {
            throw NativeControlError("Übergabe an Claude nicht bestätigt.")
        }
        return "\(session.project) · \(session.session): \(account.alias), \(selection.model)/\(selection.effort); "
            + "Codex-Goal pausiert, Claude hat Ziel und Verlauf als erste Nachricht."
    }

    /// The coordinator starts a fresh Claude conversation on the named subscription account. Without a
    /// name it keeps its chosen account or takes the only added one; it never falls back to `~/.claude`.
    func moveCoordinatorToClaude(_ action: OrchestratorAction) async throws -> String {
        guard let orchestration else { throw NativeControlError("Kein Orchestrator verbunden.") }
        let account = try coordinatorClaudeAccount(action.account)
        await modelCatalogController.load(accountID: account.id)
        let selection = Self.claudeControlSelection(action, catalog: modelCatalogController.state(for: account.id))
        var settings = orchestration.state.settings
        settings.orchestratorThreadID = nil
        settings.modelStrategy.selection = .init(
            model: selection.model, reasoningEffort: selection.effort, provider: .claudeCode,
        )
        let previous = ClaudeCoordinatorAccount.selected
        ClaudeCoordinatorAccount.selected = account.id
        guard await orchestration.updateSettings(settings) else {
            ClaudeCoordinatorAccount.selected = previous
            throw NativeControlError("Die Orchestrator-Konfiguration wurde nicht gespeichert.")
        }
        guard orchestration.state.settings.modelStrategy.selection?.effectiveProvider == .claudeCode else {
            ClaudeCoordinatorAccount.selected = previous
            throw NativeControlError("Orchestrator-Umstellung auf Claude nicht bestätigt.")
        }
        return "Orchestrator: Claude Code · \(account.alias), \(selection.model)/\(selection.effort); neues Gespräch."
    }

    /// A named Claude account, or the generic "claude" a provider-only switch carries.
    func namesClaudeCoordinator(_ reference: String?) -> Bool {
        let name = reference?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return ["claude", "claude code"].contains(name) || claudeControlAccount(reference) != nil
    }

    private func coordinatorClaudeAccount(_ reference: String?) throws -> ClaudeAccount {
        let name = reference?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let subscriptions = ClaudeAccountsController.shared.accounts.filter { !$0.isAPI }
        if ["", "claude", "claude code"].contains(name) {
            // The saved choice, not a temporary 429 fallback (TC#94), so the switch never pins the fallback.
            if let chosen = ClaudeCoordinatorAccount.explicitAccount ?? ClaudeCoordinatorAccount.account {
                return chosen
            }
            if subscriptions.count == 1, let only = subscriptions.first {
                return only
            }
            throw NativeControlError(OrchestrationError.claudeAccountMissing.localizedDescription)
        }
        guard let account = claudeControlAccount(reference), !account.isAPI else {
            throw NativeControlError(
                "Claude-Konto \(reference ?? "") ist kein hinzugefügtes Abo-Konto; nichts umgestellt.",
            )
        }
        return account
    }
}
