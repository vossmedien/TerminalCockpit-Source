import CoreDomain
import Foundation

public extension OrchestrationController {
    /// A lead's launch text ("Projekt-Lead · X / Erste Anfrage … / Übernimm die Projektkoordination …")
    /// is no order, yet task 84C123C3 showed it as running for days (report 8f34949e, 17.10.2026).
    /// The caller decides which texts are stale; their task stays the lead's bare assignment, so the
    /// lead keeps its task (lead handbacks need one) and nothing native changes.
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
