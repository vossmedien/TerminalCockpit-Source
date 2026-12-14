import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Archives only the projection after explicit review. Never completes or edits a native Goal.
    @discardableResult
    func archiveWorkflowTask(
        _ id: OrchestrationTaskID, expectedContractRevision: String,
        expectedSourceRevision: String?, reason: String,
        authorize: @MainActor () throws -> Void,
    ) async -> Bool {
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty, reason.count <= 1000 else { fail(OrchestrationError.invalidAssessment); return false }
        guard let previous = state.tasks.first(where: { $0.id == id && !$0.isArchived }),
              previous.source.kind == .nativeGoal, let owner = previous.responsibleSession,
              previous.source.nativeGoalCreatedAt != nil,
              previous.source.revision == expectedSourceRevision,
              WorkflowTaskProjection.make(state: state).first(where: { $0.id == id })?.contractRevision
              == expectedContractRevision else { fail(OrchestrationError.stale); return false }
        guard let context = contexts[owner] else { fail(OrchestrationError.notManaged); return false }
        guard delivering.insert(owner).inserted else { fail(OrchestrationError.stale); return false }
        defer { delivering.remove(owner) }
        let readStarted = Date()
        do {
            try authorize()
            let observed = try await runtime.snapshot(for: context)
            guard !Task.isCancelled, contexts[owner] == context,
                  state.tasks.first(where: { $0.id == id }) == previous,
                  Self.freshArchiveObservation(observed, context: context, since: readStarted),
                  observed.nativeGoalCreatedAt == previous.source.nativeGoalCreatedAt,
                  observed.revision == expectedSourceRevision,
                  observed.goal == previous.source.goal, observed.goalStatus == "complete",
                  observed.activeTurnID == nil, ["idle", "completed"].contains(observed.status),
                  observed.subagents?.hasMore == false,
                  observed.subagents?.items.allSatisfy({ ["idle", "completed", "closed"].contains($0.status) }) == true,
                  observed.backgroundWork.map({ !$0.isStale && !$0.hasMore }) != false,
                  observed.backgroundWork?.items.contains(where: { !$0.hasEnded }) != true,
                  archiveHasNoOutstandingWork(id) else { throw OrchestrationError.stale }
            try authorize()
            return await persistWorkflowArchive(previous, reason: reason)
        } catch { fail(error); return false }
    }
}

extension OrchestrationController {
    /// Reuses the persisted archived task as the tombstone, across restarts and runtime reattachment.
    func assignmentAfterWorkflowArchive(_ session: OrchestrationSessionContext) async -> OrchestrationTaskSource? {
        let history = state.tasks.filter { task in
            task.isArchived && task.source.kind == .nativeGoal
                && task.responsibleSession.map { Self.sameArchiveOwner($0, session.identity) } == true
                && task.snapshot.evidence.contains { $0.reference == Self.archiveReference(task.id) }
        }
        guard !history.isEmpty else {
            return .init(kind: .explicitInstruction, reference: "automatic-session-assignment", goal: "")
        }
        let matching = contexts.values.filter { Self.sameArchiveOwner($0.identity, session.identity) }
        guard matching.count == 1, let context = matching.first else { return nil }
        let readStarted = Date()
        guard let observed = try? await runtime.snapshot(for: context), !Task.isCancelled,
              contexts[context.identity] == context,
              Self.freshArchiveObservation(observed, context: context, since: readStarted),
              let createdAt = observed.nativeGoalCreatedAt, let goal = observed.goal, !goal.isEmpty else { return nil }
        // A resumed/changed original Goal is open work again. Only the unchanged completed source stays archived.
        if observed.goalStatus == "complete", history.contains(where: {
            $0.source.nativeGoalCreatedAt == createdAt && $0.source.goal == goal
        }) {
            return nil
        }
        return .init(
            kind: .nativeGoal, reference: "codex://thread/\(context.identity.threadID ?? "")/goal",
            revision: observed.revision, goal: goal, nativeGoalCreatedAt: createdAt,
        )
    }

    private static func sameArchiveOwner(
        _ lhs: OrchestrationSessionIdentity, _ rhs: OrchestrationSessionIdentity,
    ) -> Bool {
        lhs.sessionID == rhs.sessionID && lhs.accountID == rhs.accountID
            && lhs.projectID == rhs.projectID && lhs.threadID == rhs.threadID
    }

    private static func freshArchiveObservation(
        _ observed: OrchestrationRuntimeSnapshot, context: OrchestrationSessionContext, since started: Date,
    ) -> Bool {
        observed.identity == context.identity && observed.goalReadStartedAt.map { $0 >= started } == true
            && observed.capturedAt >= started && observed.turnListRead
    }

    private static func archiveReference(_ id: OrchestrationTaskID) -> String {
        "cockpit://tasks/\(id.rawValue.uuidString)/archive"
    }

    private func archiveHasNoOutstandingWork(_ id: OrchestrationTaskID) -> Bool {
        guard let row = WorkflowTaskProjection.make(state: state).first(where: { $0.id == id }),
              row.decision == nil, row.task.snapshot.blocker == nil,
              row.task.snapshot.status != .decisionRequired,
              row.criteria.allSatisfy({ $0.status == .passed }), completionBlocker(for: id) == nil,
              !state.tasks.contains(where: { !$0.isArchived && $0.snapshot.dependencies.contains(id) }),
              !state.journal.contains(where: {
                  $0.taskID == id && [.sending, .unknown, .accepted].contains($0.deliveryState)
              }) else { return false }
        return true
    }

    private func persistWorkflowArchive(_ previous: OrchestrationTask, reason: String) async -> Bool {
        guard let index = state.tasks.firstIndex(where: { $0 == previous }) else { return false }
        let oldJournal = state.journal.filter { $0.taskID == previous.id }
        generation += 1
        state.tasks[index].archivedAt = Date()
        state.tasks[index].snapshot.isFresh = false
        state.tasks[index].snapshot.evidence.append(.init(
            reference: Self.archiveReference(previous.id), summary: reason, recordedAt: Date(),
        ))
        archiveDecisions(for: previous.id)
        let submitted = state.tasks[index]
        let submittedJournal = Dictionary(uniqueKeysWithValues: state.journal.filter { $0.taskID == previous.id }
            .map { ($0.actionID, $0) })
        do {
            try await persist()
            snapshots[previous.id] = nil
            pending.removeAll { $0 == previous.id }
            dependencyRefreshes.remove(previous.id)
            notice = nil
            return true
        } catch {
            if let current = state.tasks.firstIndex(where: { $0 == submitted }) {
                state.tasks[current] = previous
            }
            for old in oldJournal {
                if let current = state.journal.firstIndex(where: {
                    $0.actionID == old.actionID && $0 == submittedJournal[old.actionID]
                }) {
                    state.journal[current] = old
                }
            }
            fail(error)
            return false
        }
    }
}
