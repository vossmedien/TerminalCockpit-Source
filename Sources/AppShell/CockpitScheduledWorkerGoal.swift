import AutomationDomain
import ClaudeCLIAdapter
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

/// Initial input acceptance is not proof that a scheduled worker created its own goal.
@MainActor
enum CockpitScheduledWorkerGoal {
    /// A scheduled launch must carry its own bounded Goal before storage or process work.
    static func boundAction(
        _ original: OrchestratorAction, goal: String?, intentID: String,
    ) throws -> OrchestratorAction {
        guard let goal else {
            throw NativeControlError("Eine geplante neue Sitzung braucht einen vollständigen eigenen Goalauftrag.")
        }
        var action = original
        action.goal = try CockpitScheduledWorkerPayload.goal(intentID: intentID, instruction: goal)
        if action.task?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            action.task = goal
        }
        return action
    }

    static func matches(
        _ record: NativeInstructionRecord, objective: String?, createdAt: Int64? = nil,
        requestedGoal: String? = nil,
    ) -> Bool {
        let receipt = record.receipt
        guard let plan = receipt.launchPlan else { return true }
        guard receipt.launchState == .bound, [.accepted, .resultSubmitted, .verified].contains(receipt.phase),
              receipt.observedThreadID != nil, receipt.nativeTurnID != nil,
              plan.handoffID == receipt.intentID,
              let goal = expectedGoal(record, requestedGoal: requestedGoal),
              let objective, CockpitScheduledWorkerPayload.goalDigest(goal) == plan.requestedGoalDigest
        else { return false }
        if plan.providerIdentifier == "claude" {
            let condition = String(CockpitClaudeGoals.command(for: goal).dropFirst("/goal ".count))
            return CockpitSessionInputs.exactGoal(objective, condition)
        }
        guard let createdAt, createdAt >= Int64((receipt.launchBeganAt ?? receipt.queuedAt).timeIntervalSince1970)
        else { return false }
        return CockpitSessionInputs.exactGoal(objective, goal)
    }

    private static func expectedGoal(_ record: NativeInstructionRecord, requestedGoal: String?) -> String? {
        if record.receipt.authorizationScope == ScheduledOrchestratorInstruction.authorizationScope,
           let goal = requestedGoal, !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return goal
        }
        if let instruction = record.workDraft?.taskInstruction {
            return try? CockpitScheduledWorkerPayload.goal(intentID: record.receipt.intentID, instruction: instruction)
        }
        return nil
    }
}

extension CockpitRootView {
    /// Read only; a missing or changed goal never starts or resends the original worker.
    func scheduledWorkerGoalIsObserved(_ record: NativeInstructionRecord) async throws -> Bool {
        let receipt = record.receipt
        guard let plan = receipt.launchPlan else { return true }
        guard let session = windowRegistry.hotSession(for: receipt.target.sessionID),
              session.accountID == receipt.target.accountID, session.projectID == receipt.target.projectID,
              session.path == plan.workingDirectory,
              session.isClaudeSession == (receipt.target.engineIdentifier == "claude"),
              let threadID = receipt.observedThreadID, session.threadID == threadID else { return false }
        let currentBinding = scheduledWorkerGoalBinding(session)
        let handoff = matchingWorkerHandoff(receipt)
        let before = await nativeInstructionTarget(session)
        let evidence = try await readScheduledWorkerGoal(
            record, session: session, threadID: threadID, requestedGoal: handoff?.goal,
        )
        let after = await nativeInstructionTarget(session)
        let current = try await NativeInstructionJournal.shared.lookup(receipt.intentID)
        try await evidence.lease?.validateBinding()
        guard before == after, currentBinding(), current?.receipt == receipt,
              matchingWorkerHandoff(receipt) == handoff else { return false }
        return evidence.matches
    }

    func scheduledWorkerGoalBinding(_ session: WorkspaceSession) -> @MainActor () -> Bool {
        let source = RuntimeSwitchSourceBinding(session), history = session.effectiveHistoryAccountID
        let runtime = runtimeStore.runtime(for: session.id), process = runtime?.lifecycle.existingProcessIdentity
        let frontend = codexCLIIdentifier(session.id)
        let backend = orchestration?.currentContext(forSession: session.id)?.identity
        return {
            !Task.isCancelled && workspaceSessions.contains {
                RuntimeSwitchSourceBinding($0) == source && $0.effectiveHistoryAccountID == history
            } && runtimeStore.runtime(for: session.id) === runtime
                && runtime?.lifecycle.existingProcessIdentity == process
                && codexCLIIdentifier(session.id) == frontend
                && orchestration?.currentContext(forSession: session.id)?.identity == backend
        }
    }

    private func readScheduledWorkerGoal(
        _ record: NativeInstructionRecord, session: WorkspaceSession, threadID: String, requestedGoal: String?,
    ) async throws -> (matches: Bool, lease: NativeWorkReadLease?) {
        if session.isClaudeSession {
            guard let conversation = UUID(uuidString: threadID) else { return (false, nil) }
            let directory = URL(fileURLWithPath: session.path)
            let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
            let transcript = await Task.detached(priority: .utility) {
                ClaudeTranscript.read(
                    sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                )
            }.value
            return (transcript.map {
                $0.hasGoalNotice && CockpitScheduledWorkerGoal.matches(
                    record, objective: $0.goalCondition ?? $0.achievedGoal, requestedGoal: requestedGoal,
                )
            } ?? false, nil)
        }
        return try await readCodexScheduledWorkerGoal(
            record, session: session, threadID: threadID, requestedGoal: requestedGoal,
        )
    }

    private func readCodexScheduledWorkerGoal(
        _ record: NativeInstructionRecord, session: WorkspaceSession, threadID: String, requestedGoal: String?,
    ) async throws -> (matches: Bool, lease: NativeWorkReadLease?) {
        guard let commands = sessionCommands, let lease = try await commands.nativeWorkReadLease(
            accountID: session.accountID, threadID: threadID, sessionID: session.id,
        ), lease.sessionID == session.id, lease.accountID == session.accountID,
        lease.historyAccountID == session.effectiveHistoryAccountID, lease.threadID == threadID else {
            return (false, nil)
        }
        if let backend = orchestration?.currentContext(forSession: session.id)?.identity {
            guard CockpitInactiveSessionDeactivator.leaseMatchesBackend(lease, session: session, backend: backend)
            else { return (false, nil) }
        }
        try await lease.validateBinding()
        let goal = try await commands.readThreadGoal(accountID: record.receipt.target.accountID, threadID: threadID)
        try await lease.validateBinding()
        return (CockpitScheduledWorkerGoal.matches(
            record, objective: goal?.objective, createdAt: goal?.createdAt, requestedGoal: requestedGoal,
        ), lease)
    }
}
