import CodexAPI
import CoreDomain
import Foundation

/// What another provider needs to continue a Codex thread it cannot open itself.
public struct SessionProviderHandoff: Sendable {
    /// Its `goal` is the source's native goal while it can still be pursued, never a chat message.
    public let context: CodexHandoffContext
    /// The original goal, including identity and budget, paused by this handoff only.
    /// A later rollback must never resume a different goal or one paused by the user.
    public let pausedGoalState: CodexThreadGoalSnapshot?
    /// The source's native goal state when it was read; nil without a readable goal.
    public var goalState: CodexThreadGoalState?
    /// What Claude takes over as its own `/goal`: every agent keeps its objective, a blocked one
    /// too (its blocker goes into the handover). `context.goal` stays the continuable objective.
    public var claudeGoal: String?
}

public enum SessionProviderGoalExpectation: Sendable {
    /// Includes a confirmed absent goal; an intervening goal must never be paused as ours.
    case observed(CodexThreadGoalSnapshot?)
}

public extension SessionCommandCoordinator {
    /// Stops the source's native goal and turn so only the new provider works on, then reads goal,
    /// plan and recent visible history for the handover message.
    func prepareProviderHandoff(
        _ source: ProjectSessionReference,
        turnPolicy: SessionHandoffTurnPolicy,
        waitTimeout: Duration = .seconds(300),
        expectedContext: CodexHandoffContext? = nil,
        expectedGoal: SessionProviderGoalExpectation? = nil,
        authorize: @escaping @Sendable () async throws -> Void = {},
    ) async throws -> SessionProviderHandoff {
        let history = historyAccountID(for: source.account.id, threadID: source.threadID)
        let commander = try await threadCommander(accountID: source.account.id, threadID: source.threadID)
        let nativeGoal = try await commander.readThreadGoal(threadID: source.threadID)
        if case let .observed(expected)? = expectedGoal, nativeGoal != expected {
            throw SessionHandoffError.sourceChanged
        }
        // A usage-limited goal resumes by itself once its limit resets, so it is paused exactly like
        // an active one; a failed handoff never resumes it (restore only resumes active goals).
        let pausable = [.active, .usageLimited].contains(nativeGoal?.state) ? nativeGoal : nil
        let expected = pausable.map(Self.pausedProviderGoal) ?? nativeGoal
        let pauseAttempt = ProviderGoalPauseAttempt()
        do {
            try await pauseProviderGoal(
                pausable, source: source, history: history, commander: commander, attempt: pauseAttempt,
                authorize: authorize,
            )
            try await requireProviderGoal(expected, source: source, history: history, commander: commander)
            try await settleSourceTurn(
                threadID: source.threadID, commander: commander, policy: turnPolicy, timeout: waitTimeout,
                authorize: authorize,
            )
            try await requireProviderGoal(expected, source: source, history: history, commander: commander)
            let context = try await commander.readHandoffContext(
                threadID: source.threadID, limits: .init(maximumMessages: 16, maximumCharacters: 20000),
            )
            try await requireProviderGoal(expected, source: source, history: history, commander: commander)
            let preparedContext = context.withGoal(Self.continuableObjective(nativeGoal))
            try preparedContext.requirePreviewMatch(expectedContext)
            try await authorize()
            return .init(
                context: preparedContext, pausedGoalState: pausable, goalState: nativeGoal?.state,
                claudeGoal: Self.claudeObjective(nativeGoal),
            )
        } catch {
            let pausedByHandoff = await pauseAttempt.wasAuthorized
            await restoreProviderHandoff(
                source, pausedGoalState: pausedByHandoff ? pausable : nil,
                authorize: authorize,
            )
            throw error
        }
    }

    /// The history's first user message is often an old instruction (a provider switch, a resource
    /// note), so only the native goal counts; a met or blocked one would only restart work in vain.
    static func continuableObjective(_ goal: CodexThreadGoalSnapshot?) -> String? {
        guard let goal, [.active, .paused, .usageLimited, .budgetLimited].contains(goal.state) else { return nil }
        let objective = goal.objective.trimmingCharacters(in: .whitespacesAndNewlines)
        return objective.isEmpty ? nil : objective
    }

    /// The goal Claude carries on with: a continuable one, or a blocked one whose blocker the
    /// handover names. A met goal is not restarted; no goal stays no goal.
    static func claudeObjective(_ goal: CodexThreadGoalSnapshot?) -> String? {
        if let continuable = continuableObjective(goal) {
            return continuable
        }
        guard let goal, goal.state == .blocked else { return nil }
        let objective = goal.objective.trimmingCharacters(in: .whitespacesAndNewlines)
        return objective.isEmpty ? nil : objective
    }

    /// Restores only the original active goal this handoff paused, through the existing exact
    /// native resume and reserve gates. Changed, user-paused or blocked goals remain untouched.
    func restoreProviderHandoff(
        _ source: ProjectSessionReference, pausedGoalState: CodexThreadGoalSnapshot?,
        authorize: @escaping @Sendable () async throws -> Void = {},
    ) async {
        guard let original = pausedGoalState, original.state == .active else { return }
        let history = historyAccountID(for: source.account.id, threadID: source.threadID)
        guard let commander = try? await threadCommander(accountID: source.account.id, threadID: source.threadID),
              await (try? commander.readThreadGoal(threadID: source.threadID)) == Self.pausedProviderGoal(original),
              historyAccountID(for: source.account.id, threadID: source.threadID) == history else { return }
        _ = try? await resumePausedThreadGoal(
            accountID: source.account.id, threadID: source.threadID, expectedGoal: original, origin: .automatic,
        ) {
            try await authorize()
            try await self.requireProviderHistory(source, history: history)
            try await authorize()
        }
    }
}

private extension SessionCommandCoordinator {
    static func pausedProviderGoal(_ goal: CodexThreadGoalSnapshot) -> CodexThreadGoalSnapshot {
        .init(objective: goal.objective, state: .paused, tokenBudget: goal.tokenBudget, createdAt: goal.createdAt)
    }

    func requireProviderHistory(_ source: ProjectSessionReference, history: AccountID) throws {
        guard historyAccountID(for: source.account.id, threadID: source.threadID) == history else {
            throw SessionHandoffError.sourceChanged
        }
    }

    func pauseProviderGoal(
        _ goal: CodexThreadGoalSnapshot?, source: ProjectSessionReference, history: AccountID,
        commander: any CodexSessionCommanding, attempt: ProviderGoalPauseAttempt,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        try Task.checkCancellation()
        try requireProviderHistory(source, history: history)
        guard let goal else { return }
        guard try await commander.pauseActiveThreadGoal(threadID: source.threadID, expectedGoal: goal, authorize: {
            try await authorize()
            try await self.requireProviderHistory(source, history: history)
            await attempt.markAuthorized()
            try await authorize()
        }) else { throw SessionHandoffError.sourceChanged }
        // An idempotent success on a goal another caller already paused is not our mutation.
        guard await attempt.wasAuthorized else { throw SessionHandoffError.sourceChanged }
    }

    func requireProviderGoal(
        _ goal: CodexThreadGoalSnapshot?, source: ProjectSessionReference, history: AccountID,
        commander: any CodexSessionCommanding,
    ) async throws {
        try Task.checkCancellation()
        try requireProviderHistory(source, history: history)
        guard try await commander.readThreadGoal(threadID: source.threadID) == goal else {
            throw SessionHandoffError.sourceChanged
        }
        try requireProviderHistory(source, history: history)
    }
}

/// A call-local observation of reaching the existing native mutation boundary, not a new authority.
private actor ProviderGoalPauseAttempt {
    private(set) var wasAuthorized = false
    func markAuthorized() {
        wasAuthorized = true
    }
}

public extension SessionCommandCoordinator {
    /// Confirms a terminal submission without opening a writer or inferring from injected handoff items.
    func hasExactUserTurn(accountID: AccountID, threadID: String, text: String) async throws -> Bool {
        try await threadCommander(accountID: accountID, threadID: threadID).hasExactUserTurn(
            threadID: threadID,
            text: text,
        )
    }

    /// Reads the original injected migration instruction from the target rollout without opening a writer.
    func readInjectedHandoffText(accountID: AccountID, threadID: String) async throws -> String? {
        try await threadCommander(accountID: accountID, threadID: threadID).readInjectedHandoffText(threadID: threadID)
    }

    /// Hands work done outside Codex (e.g. by Claude Code) to a Codex thread: back into the
    /// thread the work came from, or into a new one in `workingDirectory`. Returns the thread id.
    func receiveExternalHandoff(
        accountID: AccountID,
        existingThreadID: String?,
        reactivateGoal: Bool,
        workingDirectory: URL,
        model: String?,
        sourceThreadID: String? = nil,
        reasoningEffort: String? = nil,
        sourceName: String,
        sourceAccountName: String,
        context: CodexHandoffContext,
        permissions: SessionPermissionConfiguration? = nil, coordinationOnly: Bool = false,
        autoCompactTokenLimit: Int? = nil, authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> String {
        let commander: any CodexSessionCommanding = if let existingThreadID {
            try await threadCommander(accountID: accountID, threadID: existingThreadID)
        } else {
            try self.commander(for: accountID)
        }
        let configuration = try await handoffConfiguration(
            commander, permissions: permissions, coordinationOnly: coordinationOnly, limit: autoCompactTokenLimit,
        )
        let envelope = CodexHandoffEnvelope(
            sourceThreadID: sourceThreadID ?? existingThreadID ?? "external-provider",
            sourceSessionName: sourceName, sourceAccountName: sourceAccountName,
            context: context, model: model, reasoningEffort: reasoningEffort,
            developerInstructions: nativeDeveloperInstructions, permissions: permissions,
            configuration: configuration,
        )
        let threadID = if let authorize {
            try await commander.prepareExternalHandoff(
                existingThreadID: existingThreadID, workingDirectory: workingDirectory, envelope: envelope,
                authorize: authorize,
            )
        } else {
            try await commander.prepareExternalHandoff(
                existingThreadID: existingThreadID, workingDirectory: workingDirectory, envelope: envelope,
            )
        }
        if reactivateGoal {
            try await authorize?()
            try? await commander.setThreadGoalStatus(threadID: threadID, status: .active)
        }
        return threadID
    }
}

private extension SessionCommandCoordinator {
    /// The scoped native configuration a lead's handoff target starts with, carrying the Cockpit's
    /// compaction limit; nil for an ordinary target, which keeps its native settings.
    func handoffConfiguration(
        _ commander: any CodexSessionCommanding, permissions: SessionPermissionConfiguration?,
        coordinationOnly: Bool, limit: Int?,
    ) async throws -> Data? {
        guard coordinationOnly || permissions != nil else { return nil }
        guard !coordinationOnly || permissions == .restrictiveFallback,
              let native = commander as? any CodexNativeQuestionConnecting
        else { throw CodexInstructionSourceError.runtimeUnavailable }
        let scoped = try await native.nativeSessionConfiguration(
            orchestrationMemoryConfiguration(for: .disabled), coordinationOnly: coordinationOnly,
        )
        return try CodexCompactionLimit.applying(limit, to: scoped)
    }
}
