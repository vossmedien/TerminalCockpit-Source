import CoreDomain
import Foundation
import OrchestrationFeature

/// Which open tasks still carry only a lead's launch text: the role pattern (all wordings, not only
/// the newest), an hour after the launch and without a live native goal on that very text.
@MainActor
enum CockpitStaleLeadLaunchTasks {
    static let minimumAge: TimeInterval = 60 * 60
    static let interval: TimeInterval = 10 * 60
    static var lastRun = Date.distantPast

    static func isStale(_ task: OrchestrationTask, launchedAt: Date?, ownerHasLiveGoal: Bool, now: Date) -> Bool {
        guard !task.isArchived, task.source.kind == .explicitInstruction,
              ProjectLeadGoal.isRoleGoal(task.source.goal), !ownerHasLiveGoal else { return false }
        // A journal that no longer holds the launch is older than its retention, so old enough.
        return launchedAt.map { now.timeIntervalSince($0) >= minimumAge } ?? true
    }

    /// The launch's request ID as its header names it ("Erste Anfrage: <UUID>").
    static func requestID(in text: String) -> String? {
        guard let range = text.range(of: "Erste Anfrage: ") else { return nil }
        let id = text[range.upperBound...].prefix(36)
        return UUID(uuidString: String(id)) == nil ? nil : String(id)
    }
}

extension CockpitRootView {
    func retireStaleLeadLaunchTasks(now: Date = Date()) async {
        guard isPrimaryWindow, let orchestration,
              now.timeIntervalSince(CockpitStaleLeadLaunchTasks.lastRun) >= CockpitStaleLeadLaunchTasks.interval
        else { return }
        CockpitStaleLeadLaunchTasks.lastRun = now
        let records = NativeInstructionJournal.shared.records.values
        let retired = await orchestration.retireStaleLeadLaunchOrders({ task in
            let request = CockpitStaleLeadLaunchTasks.requestID(in: task.source.goal)
            let launchedAt = request.flatMap { id in
                records.first { $0.text.contains("Erste Anfrage: \(id)") }?.receipt.queuedAt
            }
            let owner = task.responsibleSession.flatMap { identity in
                workspaceSessions.first { $0.id == identity.sessionID }
            }
            let live = owner.flatMap(cachedSessionGoal).map {
                $0.state == .active && $0.objective.map { CockpitSessionInputs.sameGoal($0, task.source.goal) } == true
            } ?? false
            return CockpitStaleLeadLaunchTasks.isStale(task, launchedAt: launchedAt, ownerHasLiveGoal: live, now: now)
        }, now: now)
        for id in retired {
            CockpitOrchestrationLog.logger.notice(
                "stale lead launch text retired from task \(id.rawValue.uuidString, privacy: .public)",
            )
        }
    }
}
