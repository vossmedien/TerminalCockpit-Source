import AutomationDomain
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func configureAccountControl(
        _ action: OrchestratorAction, execution: CockpitCompanionExecution? = nil,
        scheduledRun: ScheduledRun? = nil,
        authorizeEffect: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> String {
        try execution?.require()
        if action.kind == .setAccountReserve {
            return try await configureAccountReserve(
                action, execution: execution, scheduledRun: scheduledRun, authorizeEffect: authorizeEffect,
            )
        }
        guard let names = action.accounts, names.count >= 2, let enabled = action.enabled else {
            throw NativeControlError(
                "Eine Wechselgruppe braucht mindestens zwei ausdrücklich benannte Accounts und aktiv=true/false.",
            )
        }
        let accounts = try names.map { try controlGroupMember($0) }
        let ids = accounts.map(\.id)
        guard Set(ids).count == ids.count else { throw NativeControlError("Doppelte Accounts in der Wechselgruppe.") }
        // Without modell/reasoning the switch chooses automatically on each target account.
        guard (action.model == nil) == (action.reasoning == nil) else {
            throw NativeControlError("Modell und Denkstufe nur gemeinsam angeben oder beide weglassen.")
        }
        if action.model != nil {
            for account in accounts {
                _ = try await controlModel(action, account: account.id)
            }
        }
        try await authorizeEffect?()
        try Task.checkCancellation()
        guard orchestration?.state.settings.mode == .steer else {
            throw NativeControlError("Die Steuerfreigabe wurde inzwischen geändert.")
        }
        try execution?.require()
        guard (execution == nil && authorizeEffect == nil) || accounts.allSatisfy({ groupMemberIsUsable($0.id) })
        else { throw NativeControlError("Die Zielaccounts wurden inzwischen geändert.") }
        return try saveAccountFallbackGroup(action, ids: ids, names: accounts.map(\.alias), enabled: enabled)
    }

    /// A Codex profile or a Claude Code account, by exact name or ID; one match across both.
    private func controlGroupMember(_ reference: String) throws -> (id: AccountID, alias: String) {
        // One match across both stores; a shared alias is ambiguous, never resolved to either side.
        guard let account = AccountReserveChange.resolve(reference, among: accountReserveCandidates()) else {
            throw NativeControlError(
                "Account nicht eindeutig. Bitte einen vorhandenen Account mit exaktem Namen oder ID nennen.",
            )
        }
        return (account.id, account.alias)
    }

    private func groupMemberIsUsable(_ id: AccountID) -> Bool {
        if ClaudeSessionSupport.isClaude(id) {
            return ClaudeAccountsController.shared.account(id) != nil
        }
        return accountController.accounts.contains { $0.id == id && $0.status.permitsSessionCreation }
    }

    private func saveAccountFallbackGroup(
        _ action: OrchestratorAction, ids: [AccountID], names: [String], enabled: Bool,
    ) throws -> String {
        var groups = CockpitAccountFallbackGroups.load()
        let index = groups.firstIndex { Set($0.accountIDs) == Set(ids) }
        // The named order becomes the switch order.
        let group = CockpitAccountFallbackGroup(
            id: index.map { groups[$0].id } ?? UUID(),
            members: ids.map { .init(accountID: $0, model: action.model, reasoningEffort: action.reasoning) },
            enabled: enabled,
        )
        if let index {
            groups[index] = group
        } else {
            groups.append(group)
        }
        guard CockpitAccountFallbackGroups.save(groups) else {
            throw NativeControlError(
                "Wechselgruppe nicht gespeichert: Accounts dürfen nicht in mehreren aktiven Gruppen liegen.",
            )
        }
        let displayNames = names.joined(separator: " → ")
        return "Wechselgruppe \(displayNames) \(enabled ? "aktiviert" : "deaktiviert")."
    }

    private func configureAccountReserve(
        _ action: OrchestratorAction, execution: CockpitCompanionExecution?, scheduledRun: ScheduledRun?,
        authorizeEffect: (@Sendable () async throws -> Void)?,
    ) async throws -> String {
        let member = try controlGroupMember(action.account ?? "")
        if ClaudeSessionSupport.isClaude(member.id) {
            return try await configureClaudeReserve(
                action, member: member, execution: execution, scheduledRun: scheduledRun,
                authorizeEffect: authorizeEffect,
            )
        }
        let account = try controlAccount(action.account)
        guard let percent = action.reservePercent, (0 ... 100).contains(percent) else {
            throw NativeControlError("Die Accountreserve muss zwischen 0 und 100 Prozent liegen.")
        }
        try execution?.require()
        let authorization = try await scheduledAccountReserveAuthorization(
            account: account, run: scheduledRun, execution: execution, authorizeEffect: authorizeEffect,
        )
        guard await accountController.setWorkReserve(
            id: account.id, remainingPercent: percent, schedule: authorization.schedule,
            authorize: authorization.authorize,
        ) else {
            throw NativeControlError(accountController.notice ?? "Accountreserve konnte nicht gespeichert werden.")
        }
        await synchronizeAccountWorkReserves()
        return "\(account.alias): Accountreserve \(percent) % gespeichert. "
            + "Projektarbeit hält an der Grenze; Steuerung bleibt möglich."
    }

    /// A Claude account's reserve only steers its switch group and its offer for new sessions; it is set
    /// from the direct chat, not from a scheduled run, whose grant covers Codex profiles only.
    private func configureClaudeReserve(
        _ action: OrchestratorAction, member: (id: AccountID, alias: String),
        execution: CockpitCompanionExecution?, scheduledRun: ScheduledRun?,
        authorizeEffect: (@Sendable () async throws -> Void)?,
    ) async throws -> String {
        guard let percent = action.reservePercent, (0 ... 100).contains(percent) else {
            throw NativeControlError("Die Accountreserve muss zwischen 0 und 100 Prozent liegen.")
        }
        guard scheduledRun == nil else {
            throw NativeControlError("Eine Claude-Reserve wird nur direkt im Chat gesetzt, nicht per Termin.")
        }
        try await authorizeEffect?()
        try execution?.require()
        guard ClaudeAccountsController.shared.setWorkReserve(member.id, percent: percent) else {
            throw NativeControlError("Accountreserve konnte nicht gespeichert werden.")
        }
        return "\(member.alias): Accountreserve \(percent) % gespeichert. "
            + "Die Wechselgruppe wechselt an dieser Grenze."
    }
}
