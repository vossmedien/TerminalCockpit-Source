import CodexAPI
import CoreDomain
import Foundation

extension SessionCommandCoordinator {
    /// Same-provider switch: reuse the original SQLite/rollout store, never export/import a goal.
    func rebindNativeThread(
        _ threadID: String, from sourceAccountID: AccountID, to targetAccountID: AccountID,
        turnPolicy: SessionHandoffTurnPolicy, modelSelection: SessionModelSelection?, waitTimeout: Duration,
        permissions: SessionPermissionConfiguration? = nil,
        coordinationOnly: Bool = false, memory: MemoryPackConfiguration = .disabled,
        autoCompactTokenLimit: Int? = nil, stopSource: @Sendable () async throws -> Void,
        authorize: @Sendable () async throws -> Void,
    ) async throws -> SessionThreadTransferOutcome {
        let historyID = historyAccountID(for: sourceAccountID, threadID: threadID)
        let source = try await threadCommander(accountID: sourceAccountID, threadID: threadID)
        let target = try await historyCommander(accountID: targetAccountID, historyAccountID: historyID)
        // The role configuration is applied to the moved thread only; it carries the compaction limit too.
        let configuration = try await permissions == nil ? nil : CodexCompactionLimit.applying(
            autoCompactTokenLimit,
            to: transferredRoleConfiguration(target, memory: memory, coordinationOnly: coordinationOnly),
        )
        try await authorize()
        let before = try await source.readThreadGoal(threadID: threadID)
        let targetGoal = try await target.readThreadGoal(threadID: threadID)
        guard before == targetGoal else { throw CodexThreadTransferError.targetCannotReadThread }
        try await authorize()
        try await stopSource()
        try await authorize()
        try await settleSourceTurn(threadID: threadID, commander: source, policy: turnPolicy, timeout: waitTimeout)
        try await authorize()
        // Validate the same native history after the former writer has exited. No rollback resumes
        // a former account: a failed target stays stopped and both histories remain untouched.
        _ = try await target.isTurnActive(threadID: threadID)
        try await authorize()
        if let modelSelection {
            try await configureTransferredSelection(
                target,
                threadID: threadID,
                selection: modelSelection,
                permissions: permissions,
                configuration: configuration,
            )
            try await authorize()
        }
        try await resumeShutdownPausedGoal(
            before, threadID: threadID, target: target, targetAccountID: targetAccountID, authorize: authorize,
        )
        historyBindings[.init(accountID: targetAccountID, threadID: threadID)] = historyID
        return .init(threadID: threadID, account: target.account, goal: before, historyAccountID: historyID)
    }

    private func transferredRoleConfiguration(
        _ target: any CodexSessionCommanding,
        memory: MemoryPackConfiguration, coordinationOnly: Bool,
    ) async throws -> Data {
        guard let native = target as? any CodexNativeQuestionConnecting
        else { throw CodexThreadTransferError.unavailable }
        return try await native.nativeSessionConfiguration(
            orchestrationMemoryConfiguration(for: memory),
            coordinationOnly: coordinationOnly,
        )
    }

    private func configureTransferredSelection(
        _ target: any CodexSessionCommanding, threadID: String, selection: SessionModelSelection,
        permissions: SessionPermissionConfiguration?, configuration: Data?,
    ) async throws {
        if let permissions {
            guard let configuration else { throw CodexThreadTransferError.unavailable }
            try await target.configureTransferredThread(
                threadID: threadID, model: selection.model, reasoningEffort: selection.reasoningEffort,
                permissions: permissions, configuration: configuration,
            )
        } else {
            try await target.configureTransferredThread(
                threadID: threadID, model: selection.model, reasoningEffort: selection.reasoningEffort,
            )
        }
    }

    /// Stopping the former CLI can pause its active goal in the shared store. Resume exactly that
    /// original goal on the target; user-paused, changed, blocked or reserve-limited goals stay.
    private func resumeShutdownPausedGoal(
        _ before: CodexThreadGoalSnapshot?, threadID: String, target: any CodexSessionCommanding,
        targetAccountID: AccountID, authorize: @Sendable () async throws -> Void,
    ) async throws {
        guard let before, before.state == .active, !workRestrictedAccounts.contains(targetAccountID) else { return }
        let paused = CodexThreadGoalSnapshot(
            objective: before.objective, state: .paused, tokenBudget: before.tokenBudget, createdAt: before.createdAt,
        )
        guard try await target.readThreadGoal(threadID: threadID) == paused else { return }
        // The resume finishes inside this call, so the caller's authorization never outlives it.
        try await withoutActuallyEscaping(authorize) { authorize in
            guard try await target.resumePausedThreadGoal(
                threadID: threadID, expectedGoal: before, origin: .automatic, authorize: authorize,
            ) else { throw NativeAccountGoalResumeUnconfirmed() }
        }
    }
}

private struct NativeAccountGoalResumeUnconfirmed: LocalizedError {
    var errorDescription: String? {
        String(localized: "Das ursprüngliche Ziel ist nach dem Kontowechsel nicht bestätigt aktiv.", bundle: .main)
    }
}
