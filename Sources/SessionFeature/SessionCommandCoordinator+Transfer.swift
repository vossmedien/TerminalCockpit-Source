import CodexAPI
import CoreDomain
import Foundation

public struct SessionThreadTransferOutcome: Sendable {
    public let threadID: String
    public let account: CodexAccountDescriptor
    public let goal: CodexThreadGoalSnapshot?
    public let historyAccountID: AccountID?

    public init(
        threadID: String,
        account: CodexAccountDescriptor,
        goal: CodexThreadGoalSnapshot?,
        historyAccountID: AccountID? = nil,
    ) {
        self.threadID = threadID
        self.account = account
        self.goal = goal
        self.historyAccountID = historyAccountID
    }
}

public extension SessionCommandCoordinator {
    /// Moves the same thread and history. Recreating its native goal requires explicit consent.
    /// The source copy stays as history; an authorized source goal is paused before import.
    func transferThread(
        _ source: ProjectSessionReference,
        to targetAccountID: AccountID,
        turnPolicy: SessionHandoffTurnPolicy,
        modelSelection: SessionModelSelection? = nil,
        allowsNativeGoalRecreation: Bool = false,
        permissions: SessionPermissionConfiguration? = nil,
        coordinationOnly: Bool = false, autoCompactTokenLimit: Int? = nil,
        waitTimeout: Duration = .seconds(300),
        stopSource: @Sendable () async throws -> Void = {},
        authorize: @Sendable () async throws -> Void = {},
    ) async throws -> SessionThreadTransferOutcome {
        try await transferThread(
            source.threadID, from: source.account.id, to: targetAccountID,
            turnPolicy: turnPolicy, modelSelection: modelSelection,
            allowsNativeGoalRecreation: allowsNativeGoalRecreation,
            permissions: permissions, coordinationOnly: coordinationOnly, memory: source.memory,
            autoCompactTokenLimit: autoCompactTokenLimit, waitTimeout: waitTimeout,
            stopSource: stopSource, authorize: authorize,
        )
    }

    /// The coordinator has a native thread without a workspace tile; use the same transfer.
    func transferThread(
        _ threadID: String, from sourceAccountID: AccountID, to targetAccountID: AccountID,
        turnPolicy: SessionHandoffTurnPolicy, modelSelection: SessionModelSelection? = nil,
        allowsNativeGoalRecreation: Bool = false,
        permissions: SessionPermissionConfiguration? = nil,
        coordinationOnly: Bool = false, memory: MemoryPackConfiguration = .disabled,
        autoCompactTokenLimit: Int? = nil, waitTimeout: Duration = .seconds(300),
        stopSource: @Sendable () async throws -> Void = {},
        authorize: @Sendable () async throws -> Void = {},
    ) async throws -> SessionThreadTransferOutcome {
        try await authorize()
        guard !coordinationOnly || permissions == nil || permissions == .restrictiveFallback
        else { throw CodexThreadTransferError.unavailable }
        let permissions = permissions ?? (coordinationOnly ? .restrictiveFallback : nil)
        guard permissions == nil || (historyCommanderProvider != nil && modelSelection != nil)
        else { throw CodexThreadTransferError.unavailable }
        guard sourceAccountID != targetAccountID else { throw SessionHandoffError.sameAccount }
        if historyCommanderProvider != nil {
            return try await rebindNativeThread(
                threadID, from: sourceAccountID, to: targetAccountID, turnPolicy: turnPolicy,
                modelSelection: modelSelection, waitTimeout: waitTimeout,
                permissions: permissions, coordinationOnly: coordinationOnly, memory: memory,
                autoCompactTokenLimit: autoCompactTokenLimit, stopSource: stopSource, authorize: authorize,
            )
        }
        return try await importTransferredThread(
            threadID, from: sourceAccountID, to: targetAccountID, turnPolicy: turnPolicy,
            modelSelection: modelSelection, allowsNativeGoalRecreation: allowsNativeGoalRecreation,
            waitTimeout: waitTimeout, stopSource: stopSource, authorize: authorize,
        )
    }

    private func importTransferredThread(
        _ threadID: String, from sourceAccountID: AccountID, to targetAccountID: AccountID,
        turnPolicy: SessionHandoffTurnPolicy, modelSelection: SessionModelSelection? = nil,
        allowsNativeGoalRecreation: Bool = false,
        waitTimeout: Duration = .seconds(300),
        stopSource: @Sendable () async throws -> Void = {},
        authorize: @Sendable () async throws -> Void = {},
    ) async throws -> SessionThreadTransferOutcome {
        let sourceCommander = try commander(for: sourceAccountID)
        let targetCommander = try commander(for: targetAccountID)
        // Remember the goal first, then stop it in the source so a goal loop running in another
        // server does not keep appending to the rollout while it is copied. A requested model is
        // confirmed while the target goal is staged as paused, so it cannot start prematurely.
        let exported = try await sourceCommander.exportThreadTransfer(threadID: threadID)
        try await authorize()
        guard exported.goal == nil || allowsNativeGoalRecreation else {
            throw CodexThreadTransferError.nativeGoalImportUnavailable
        }
        let originalGoal = exported.goal.map(Self.targetGoal)
        let goal = workRestrictedAccounts.contains(targetAccountID) ? Self.stagedGoal(originalGoal) : originalGoal
        let stagedGoal = modelSelection.flatMap { _ in Self.stagedGoal(goal) } ?? goal
        var imported = false
        do {
            // Capture the original goal before terminating a CLI: native shutdown can pause it.
            // Copy the rollout only after shutdown/settling so its last writes are included.
            try await prepareTransferSource(
                exported, threadID: threadID, commander: sourceCommander, policy: turnPolicy, timeout: waitTimeout,
                stopSource: stopSource, authorize: authorize,
            )
            try await authorize()
            try await targetCommander.importThreadTransfer(.init(
                threadID: exported.threadID, rolloutFile: exported.rolloutFile,
                relativeRolloutPath: exported.relativeRolloutPath, goal: stagedGoal,
                allowsNativeGoalRecreation: allowsNativeGoalRecreation,
            ))
            imported = true
            try await authorize()
            try await finishTransferTarget(
                threadID: exported.threadID, commander: targetCommander, modelSelection: modelSelection,
                goal: goal, stagedGoal: stagedGoal, authorize: authorize,
            )
            try await authorize()
        } catch {
            // A revoked execution grant must never reactivate work on either account.
            await rollbackTransfer(
                exported, imported: imported, source: sourceCommander, target: targetCommander, authorize: authorize,
            )
            throw error
        }
        return SessionThreadTransferOutcome(threadID: exported.threadID, account: targetCommander.account, goal: goal)
    }

    internal static func targetGoal(_ goal: CodexThreadGoalSnapshot) -> CodexThreadGoalSnapshot {
        guard goal.state == .usageLimited else { return goal }
        return .init(objective: goal.objective, state: .active, tokenBudget: goal.tokenBudget)
    }

    private func prepareTransferSource(
        _ package: CodexThreadTransferPackage, threadID: String, commander: any CodexSessionCommanding,
        policy: SessionHandoffTurnPolicy, timeout: Duration,
        stopSource: @Sendable () async throws -> Void, authorize: @Sendable () async throws -> Void,
    ) async throws {
        try await authorize()
        if let state = package.goal?.state, [.active, .usageLimited].contains(state) {
            try await commander.setThreadGoalStatus(threadID: threadID, status: .paused)
            try await authorize()
        }
        try await stopSource()
        try await authorize()
        try await settleSourceTurn(threadID: threadID, commander: commander, policy: policy, timeout: timeout)
        try await authorize()
    }

    private func finishTransferTarget(
        threadID: String, commander: any CodexSessionCommanding, modelSelection: SessionModelSelection?,
        goal: CodexThreadGoalSnapshot?, stagedGoal: CodexThreadGoalSnapshot?,
        authorize: @Sendable () async throws -> Void,
    ) async throws {
        try await authorize()
        if let modelSelection {
            try await commander.configureTransferredThread(
                threadID: threadID, model: modelSelection.model, reasoningEffort: modelSelection.reasoningEffort,
            )
            try await authorize()
        }
        if stagedGoal != goal, let goal {
            try await authorize()
            try await commander.setThreadGoalStatus(threadID: threadID, status: goal.state)
            try await authorize()
        }
    }

    private func rollbackTransfer(
        _ package: CodexThreadTransferPackage, imported: Bool,
        source: any CodexSessionCommanding, target: any CodexSessionCommanding,
        authorize: @Sendable () async throws -> Void,
    ) async {
        guard await (try? authorize()) != nil else { return }
        // An incomplete import may refer to a pre-existing target; it must never pause that goal.
        if imported {
            guard await (try? authorize()) != nil else { return }
            try? await target.setThreadGoalStatus(threadID: package.threadID, status: .paused)
        }
        if let state = package.goal?.state, [.active, .usageLimited].contains(state) {
            guard await (try? authorize()) != nil else { return }
            try? await source.setThreadGoalStatus(threadID: package.threadID, status: state)
        }
    }

    private static func stagedGoal(_ goal: CodexThreadGoalSnapshot?) -> CodexThreadGoalSnapshot? {
        guard let goal, goal.state == .active else { return goal }
        return .init(objective: goal.objective, state: .paused, tokenBudget: goal.tokenBudget)
    }
}
