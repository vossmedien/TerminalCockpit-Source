import CoreDomain
import Foundation

public extension OrchestrationController {
    @discardableResult
    func retireStaleLeadLaunchOrders(
        _ isStale: (OrchestrationTask) -> Bool, now: Date = Date(),
    ) async -> [OrchestrationTaskID] {
        await bootstrap()
        guard didLoad else { return [] }
        let parents = Set(state.workPackages.map(\.parentTaskID))
        var retired: [OrchestrationTaskID] = []
        for index in state.tasks.indices {
            let task = state.tasks[index]
            guard !task.isArchived, task.source.kind == .explicitInstruction, !parents.contains(task.id),
                  task.snapshot.completionCriteria.isEmpty, task.workflow == nil, isStale(task) else { continue }
            state.tasks[index].source.goal = ""
            state.tasks[index].snapshot.evidence.append(.init(
                reference: "cockpit://tasks/\(task.id.rawValue.uuidString)/lead-launch-text",
                summary: "Lead-Starttext ist kein Auftrag; als Zuweisung ohne Auftrag geführt.", recordedAt: now,
            ))
            retired.append(task.id)
        }
        guard !retired.isEmpty else { return [] }
        generation += 1
        invalidatePendingDecisions()
        do { try await persist() } catch { fail(error) }
        return retired
    }
}
