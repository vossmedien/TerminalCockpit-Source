import CoreDomain

public extension OrchestrationController {
    /// Persist the episode before its first note. Concurrent source changes cannot inherit it.
    /// Snapshot/read revisions may advance without changing the native Goal or its binding.
    func recordGoalStall(
        _ next: OrchestrationGoalStall?, for task: OrchestrationTask,
        replacing previous: OrchestrationGoalStall?,
    ) async -> Bool {
        guard let index = state.tasks.firstIndex(where: {
            $0.id == task.id && !$0.isArchived && $0.responsibleSession == task.responsibleSession
                && $0.source.kind == .nativeGoal && $0.source.reference == task.source.reference
                && $0.source.nativeGoalCreatedAt == task.source.nativeGoalCreatedAt
                && $0.source.goal == task.source.goal && $0.snapshot.goalStall == previous
        }) else { return false }
        guard next != previous else { return true }
        state.tasks[index].snapshot.goalStall = next
        do {
            try await persist()
            return state.tasks.contains {
                $0.id == task.id && !$0.isArchived && $0.responsibleSession == task.responsibleSession
                    && $0.source.kind == .nativeGoal && $0.source.reference == task.source.reference
                    && $0.source.nativeGoalCreatedAt == task.source.nativeGoalCreatedAt
                    && $0.source.goal == task.source.goal && $0.snapshot.goalStall == next
            }
        } catch {
            if let current = state.tasks.firstIndex(where: { $0.id == task.id && $0.snapshot.goalStall == next }) {
                state.tasks[current].snapshot.goalStall = previous
            }
            return false
        }
    }
}

public extension OrchestrationRuntimeSnapshot {
    /// The progress marks of this read (TC#144); the commit comes from the checkout.
    var restartProgress: OrchestrationRestartProgress {
        .init(messages: recentMessages)
    }
}
