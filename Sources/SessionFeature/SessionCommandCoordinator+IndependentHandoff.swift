import CodexAPI
import CoreDomain
import Foundation

public struct IndependentSessionHandoffSource: Sendable {
    public let threadID: String
    public let sessionName: String
    public let accountName: String

    public init(threadID: String, sessionName: String, accountName: String) {
        self.threadID = threadID
        self.sessionName = sessionName
        self.accountName = accountName
    }
}

/// A read-only snapshot. A goal's state is retained so a paused or met goal is never resumed implicitly.
public struct SessionHandoffSnapshot: Sendable {
    public let context: CodexHandoffContext
    public let goalState: CodexThreadGoalState?
    public let tokenBudget: Int64?

    public init(context: CodexHandoffContext, goalState: CodexThreadGoalState?, tokenBudget: Int64? = nil) {
        self.context = context
        self.goalState = goalState
        self.tokenBudget = tokenBudget
    }
}

public extension SessionCommandCoordinator {
    /// Waits for the current turn, then reads the source without stopping its CLI or changing its goal.
    func readIndependentHandoffSnapshot(
        _ source: ProjectSessionReference, waitTimeout: Duration = .seconds(300),
    ) async throws -> SessionHandoffSnapshot {
        let sourceCommander = try await threadCommander(accountID: source.account.id, threadID: source.threadID)
        try await settleSourceTurn(
            threadID: source.threadID, commander: sourceCommander, policy: .waitForCompletion, timeout: waitTimeout,
        )
        let goal = try? await sourceCommander.exportThreadTransfer(threadID: source.threadID).goal
        let context = try await sourceCommander.readHandoffContext(
            threadID: source.threadID, limits: .init(maximumMessages: 16, maximumCharacters: 20000),
        )
        return .init(
            context: context.withGoal(Self.continuableObjective(goal)), goalState: goal?.state,
            tokenBudget: goal?.tokenBudget,
        )
    }

    /// Creates an independent native thread even on the source account, with the chosen target settings.
    /// The terminal's first real continuation turn is queued by the caller after durable tile placement.
    func startIndependentHandoff(
        source: IndependentSessionHandoffSource,
        targetAccountID: AccountID, workingDirectory: URL, selection: SessionModelSelection,
        permissions: SessionPermissionConfiguration, memory: MemoryPackConfiguration,
        context: CodexHandoffContext,
    ) async throws -> CodexSessionLaunch {
        try requireProjectWork(accountID: targetAccountID)
        let targetCommander = try commander(for: targetAccountID)
        let threadID = try await receiveExternalHandoff(
            accountID: targetAccountID, existingThreadID: nil, reactivateGoal: false,
            workingDirectory: workingDirectory, model: selection.model, sourceThreadID: source.threadID,
            reasoningEffort: selection.reasoningEffort, sourceName: source.sessionName,
            sourceAccountName: source.accountName, context: context,
        )
        guard threadID != source.threadID else {
            throw SessionCommandError.missingThreadID
        }
        do {
            return try await launch(
                threadID: threadID, title: "\(source.sessionName) – Übernahme", model: selection.model,
                reasoningEffort: selection.reasoningEffort, permissions: permissions, memory: memory,
                workingDirectory: workingDirectory, commander: targetCommander,
            )
        } catch {
            let dropped = await targetCommander.dropPreparedTarget(threadID)
            guard dropped else {
                throw SessionHandoffError.rollbackFailed(
                    targetThreadID: threadID, reason: error.localizedDescription,
                )
            }
            throw SessionHandoffError.rolledBack(error.localizedDescription)
        }
    }

    /// Only a newly created target may be rolled back; source identities are never passed here.
    func rollbackIndependentHandoff(_ launch: CodexSessionLaunch) async throws {
        guard let threadID = launch.threadID else { throw SessionCommandError.missingThreadID }
        try await commander(for: launch.account.id).archiveSession(threadID: threadID)
    }
}
