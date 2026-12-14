import CoreDomain
import Foundation

public extension OrchestrationController {
    func connectedIdentity(sessionID: SessionID, accountID: AccountID) -> OrchestrationSessionIdentity? {
        contexts.keys.first { $0.sessionID == sessionID && $0.accountID == accountID }
    }

    func reselect(_ identity: OrchestrationSessionIdentity) async {
        guard contexts[identity] != nil,
              let task = state.tasks.first(where: { !$0.isArchived && $0.responsibleSession == identity }),
              !state.settings.selectedSessions.contains(identity),
              identity.threadID != state.settings.orchestratorThreadID else { return }
        generation += 1
        state.settings.selectedSessions.append(identity)
        snapshots[task.id] = nil
        enqueueDependents(of: task.id)
        do {
            try await persist()
            enqueue(task.id)
            scheduleEvaluation()
        } catch { fail(error) }
    }

    @discardableResult
    func updateTask(
        _ id: OrchestrationTaskID, instruction: String, criteria: [String],
        dependencies: [OrchestrationTaskID]? = nil, quality: WorkflowQualitySelection? = nil,
    ) async -> Bool {
        guard let index = state.tasks.firstIndex(where: { $0.id == id && !$0.isArchived }) else { return false }
        let task = state.tasks[index]
        let goal = task.source.kind == .nativeGoal ? task.source.goal
            : instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCriteria = criteria.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let requested = Set(dependencies ?? task.snapshot.dependencies)
        if let error = invalidTaskUpdate(
            goal: goal, criteria: normalizedCriteria, dependencies: requested, excluding: id,
        ) {
            notice = error
            return false
        }
        let qualityChanged = qualityChanges(quality, task: task)
        let instructionChanged = goal != task.source.goal
            || normalizedCriteria != task.snapshot.completionCriteria
            || requested != Set(task.snapshot.dependencies)
        guard instructionChanged || qualityChanged else { return true }
        generation += 1
        state.tasks[index].source.goal = goal
        state.tasks[index].snapshot.completionCriteria = normalizedCriteria
        state.tasks[index].snapshot.dependencies = state.tasks.filter { requested.contains($0.id) }.map(\.id)
        if let quality {
            var metadata = state.tasks[index].workflow ?? .init()
            metadata.risk = quality.risk
            metadata.securityRelevant = quality.securityRelevant
            metadata.visibleChange = quality.visibleChange
            state.tasks[index].workflow = metadata
        }
        if instructionChanged {
            invalidateTaskInstruction(at: index)
        }
        snapshots[id] = nil
        enqueueDependents(of: id)
        enqueue(id)
        do { try await persist() } catch { fail(error); return false }
        scheduleEvaluation()
        return true
    }

    private func qualityChanges(
        _ quality: WorkflowQualitySelection?, task: OrchestrationTask,
    ) -> Bool {
        guard let quality else { return false }
        return task.workflow?.risk != quality.risk
            || task.workflow?.isSecurityRelevant != quality.securityRelevant
            || task.workflow?.isVisibleChange != quality.visibleChange
    }

    private func invalidTaskUpdate(
        goal: String, criteria: [String], dependencies: Set<OrchestrationTaskID>,
        excluding id: OrchestrationTaskID,
    ) -> String? {
        let validIDs = Set(state.tasks.filter { $0.id != id }.map(\.id))
        guard !goal.isEmpty, goal.count <= 8000, criteria.count <= 12,
              criteria.allSatisfy({ $0.count <= 1000 }), dependencies.count <= 12,
              dependencies.isSubset(of: validIDs) else {
            return String(
                localized: """
                Auftrag erforderlich (max. 8000 Zeichen); höchstens 12 Kriterien mit je 1000 Zeichen \
                und 12 gültige Abhängigkeiten.
                """,
                bundle: .main,
            )
        }
        return nil
    }
}

extension OrchestrationController {
    func invalidateTaskInstruction(at index: Int) {
        let id = state.tasks[index].id
        invalidateParentPackageAcceptance(taskID: id)
        state.tasks[index].instructionRevision = UUID()
        state.tasks[index].snapshot.revision += 1
        state.tasks[index].snapshot.isFresh = false
        state.tasks[index].snapshot.status = .unknown
        state.tasks[index].snapshot.currentStep = nil
        state.tasks[index].snapshot.lastRelevantChange = nil
        state.tasks[index].snapshot.blocker = nil
        state.tasks[index].snapshot.evidence = []
        for journalIndex in state.journal.indices where state.journal[journalIndex].taskID == id {
            switch state.journal[journalIndex].deliveryState {
            case .proposed, .preparingDelivery:
                state.journal[journalIndex].deliveryState = .cancelled
            case .accepted:
                state.journal[journalIndex].deliveryState = .superseded
                state.journal[journalIndex].outcome = Self.supersededOutcome(state.journal[journalIndex].outcome)
            default: continue
            }
            state.journal[journalIndex].updatedAt = Date()
        }
    }

    static func supersededOutcome(_ previous: String?) -> String {
        let explanation = String(
            localized: "Durch geänderten Auftrag abgelöst. Die frühere Ausführung wurde nicht abgebrochen.",
            bundle: .main,
        )
        return [previous, explanation].compactMap(\.self).joined(separator: "\n")
    }
}
