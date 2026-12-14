import CoreDomain
import Foundation

/// Tasks whose session tile is closed or deleted and whose process no longer runs (finding #24).
/// They used to stay listed forever: `releaseAbsentSessions` only sees deleted sessions and keeps
/// unfinished work, and the confirmed-completion archive needs a live native Goal read. Here they
/// are archived reversibly or handed to the project lead; reopening the session restores them.
public extension OrchestrationController {
    static let orphanArchiveReference = "archive-orphaned"
    static let orphanRestoreReference = "unarchive"
    static let orphanReopenReference = "restored-on-reopen"

    /// The bootstrapped caller supplies current tile/process presence, including an empty set.
    /// Cached controller contexts can outlive a stopped session and do not establish liveness.
    func presence(of task: OrchestrationTask, present: Set<SessionID>) -> OrchestrationTaskPresence {
        task.presence(
            present: present,
            coordinatorThread: state.settings.orchestratorThreadID,
        )
    }

    /// `ids` nil archives every orphan of `projectID` (or of all projects when that is nil too).
    /// Only explicitly named IDs may also archive handed-over tasks (dead session, no tile).
    @discardableResult
    func archiveOrphanedTasks(
        _ ids: Set<OrchestrationTaskID>?, projectID: ProjectID?, present: Set<SessionID>,
        reason: String, actor: String,
    ) async -> [OrchestrationTaskID] {
        await bootstrap()
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard didLoad, !reason.isEmpty, reason.count <= 1000 else { return [] }
        let previous = state
        let targets = orphanCandidates(present: present, includeHandedOver: ids != nil).filter { task in
            ids.map { $0.contains(task.id) } ?? true
                && projectID.map { task.owningSession?.projectID == $0 } ?? true
        }.map(\.id)
        targets.forEach { markOrphanArchived($0, reason: reason, actor: actor) }
        return await persistOrphanChange(previous, changed: targets, verb: "archived", actor: actor)
    }

    /// Restores reversibly archived orphans; a confirmed completion archive is never touched.
    @discardableResult
    func unarchiveOrphanedTasks(
        _ ids: Set<OrchestrationTaskID>?, projectID: ProjectID?, reason: String, actor: String,
    ) async -> [OrchestrationTaskID] {
        await bootstrap()
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard didLoad, !reason.isEmpty, reason.count <= 1000 else { return [] }
        await restoreParkedOrphans(ids, projectID: projectID)
        let previous = state
        let targets = state.tasks.filter { task in
            task.isArchived && task.orphanArchive != nil
                && ids.map { $0.contains(task.id) } ?? true
                && projectID.map { task.owningSession?.projectID == $0 } ?? true
                && !hasOtherOpenTask(for: task)
        }.map(\.id)
        targets.forEach { restoreOrphan($0, reason: reason, kind: Self.orphanRestoreReference) }
        return await persistOrphanChange(previous, changed: targets, verb: "restored", actor: actor)
    }

    /// Runs with session assignment. The first pass archives all existing orphans once; later
    /// passes restore reopened sessions and settle each newly orphaned task: a finished one
    /// (`finished`: goal complete or worker report accepted) is archived, an unfinished one goes
    /// to the present project lead, and without one it is archived reversibly as well.
    func reconcileOrphanedTasks(present: Set<SessionID>, finished: Set<SessionID>) async {
        await bootstrap()
        guard didLoad else { return }
        await restoreParkedTasks(present: present)
        guard state.settings.orphanedTasksMigrated == true else {
            return await migrateOrphanedTasks(present: present)
        }
        let previous = state
        var settled = restoreReopenedSessions(present: present)
        for task in orphanCandidates(present: present) where !wasRestoredByUser(task) {
            settleOrphan(task, present: present, finished: finished)
            settled.append(task.id)
        }
        _ = await persistOrphanChange(previous, changed: settled, verb: "settled", actor: "tile-close")
    }

    /// Registration may precede the maintenance tick. Recover the original tasks before selection
    /// can create an empty replacement; this targeted restore needs no global presence snapshot.
    /// Registration only updates the loaded projection; it must not reload tasks or in-flight actions.
    func restoreOrphanedTasks(for session: SessionID) async {
        guard didLoad else { return }
        await restoreParkedTasks(present: [session])
        let previous = state
        let restored = restoreReopenedSessions(present: [session])
        _ = await persistOrphanChange(previous, changed: restored, verb: "restored", actor: "tile-reopen")
    }
}

extension OrchestrationController {
    /// Tasks that may be archived as orphaned: no live work package worker, no delivery in flight.
    /// A bare session assignment carries no work and stays with `releaseAbsentSessions`; archiving
    /// it would only make the next assignment pass create a new one for the closed tile.
    func orphanCandidates(present: Set<SessionID>, includeHandedOver: Bool = false) -> [OrchestrationTask] {
        let liveParents = Set(state.workPackages.filter { present.contains($0.owner.sessionID) }.map(\.parentTaskID))
        let inFlight = Set(state.journal.filter { [.sending, .unknown].contains($0.deliveryState) }.map(\.taskID))
        return state.tasks.filter { task in
            let presence = presence(of: task, present: present)
            return (presence == .orphaned || (includeHandedOver && presence == .handedOver)) && !task.hasNoOrder
                && !liveParents.contains(task.id) && !inFlight.contains(task.id)
        }
    }

    private func migrateOrphanedTasks(present: Set<SessionID>) async {
        let previous = state
        let targets = orphanCandidates(present: present).map(\.id)
        let reason = "Einmalige Bereinigung: Session-Kachel geschlossen oder gelöscht, kein laufender Prozess"
        targets.forEach { markOrphanArchived($0, reason: reason, actor: "migration") }
        state.settings.orphanedTasksMigrated = true
        let kept = state.tasks.count { !$0.isArchived }
        let saved = await persistOrphanChange(
            previous, changed: targets, verb: "migrated", actor: "migration", force: true,
        )
        OrchestrationLog.logger.notice(
            "orphaned-task migration: \(saved.count, privacy: .public) archived, \(kept, privacy: .public) still open",
        )
    }

    private func settleOrphan(_ task: OrchestrationTask, present: Set<SessionID>, finished: Set<SessionID>) {
        guard let owner = task.owningSession else { return }
        let isFinished = finished.contains(owner.sessionID) || task.snapshot.status == .completed
            || nativeGoalStatuses[owner.sessionID] == "complete"
        if isFinished {
            return markOrphanArchived(task.id, reason: "Kachel geschlossen; Ziel abgeschlossen", actor: "tile-close")
        }
        guard let lead = presentLead(of: owner.projectID, present: present), lead.sessionID != owner.sessionID,
              let index = state.tasks.firstIndex(where: { $0.id == task.id }) else {
            return markOrphanArchived(
                task.id, reason: "Kachel geschlossen; Ziel unerledigt, kein geöffneter Projektlead",
                actor: "tile-close",
            )
        }
        state.tasks[index].handover = .init(lead: lead, reason: "Kachel geschlossen; Ziel unerledigt")
    }

    private func presentLead(of project: ProjectID, present: Set<SessionID>) -> OrchestrationSessionIdentity? {
        guard let lead = state.settings.projectLeads?.first(where: {
            $0.projectID == project && present.contains($0.sessionID)
        }) else { return nil }
        return .init(
            accountID: lead.accountID, projectID: lead.projectID, sessionID: lead.sessionID,
            threadID: lead.threadID, runtimeIdentifier: "project-lead",
        )
    }

    private func markOrphanArchived(_ id: OrchestrationTaskID, reason: String, actor: String) {
        guard let index = state.tasks.firstIndex(where: { $0.id == id && !$0.isArchived }) else { return }
        let now = Date()
        state.tasks[index].archivedAt = now
        state.tasks[index].orphanArchive = .init(reason: reason, actor: actor, archivedAt: now)
        state.tasks[index].snapshot.isFresh = false
        state.tasks[index].snapshot.evidence.append(.init(
            reference: Self.orphanReference(id, Self.orphanArchiveReference), summary: reason, recordedAt: now,
        ))
        archiveDecisions(for: id)
        snapshots[id] = nil
        pending.removeAll { $0 == id }
        dependencyRefreshes.remove(id)
    }

    /// Reopened sessions take their task back: archived orphans are restored, handovers end.
    private func restoreReopenedSessions(present: Set<SessionID>) -> [OrchestrationTaskID] {
        var changed: [OrchestrationTaskID] = []
        for index in state.tasks.indices {
            let task = state.tasks[index]
            guard let owner = task.owningSession, present.contains(owner.sessionID) else { continue }
            if task.isArchived, task.orphanArchive != nil, !hasOtherOpenTask(for: task) {
                restoreOrphan(task.id, reason: "Session wieder geöffnet", kind: Self.orphanReopenReference)
                changed.append(task.id)
            } else if !task.isArchived, task.handover != nil {
                state.tasks[index].handover = nil
                changed.append(task.id)
            }
        }
        return changed
    }

    private func restoreOrphan(_ id: OrchestrationTaskID, reason: String, kind: String) {
        guard let index = state.tasks.firstIndex(where: { $0.id == id && $0.orphanArchive != nil }) else { return }
        state.tasks[index].archivedAt = nil
        state.tasks[index].orphanArchive = nil
        state.tasks[index].snapshot.evidence.append(.init(
            reference: Self.orphanReference(id, kind), summary: reason, recordedAt: Date(),
        ))
    }

    /// An explicit restore of a still-absent session must not be archived again by the next pass.
    func wasRestoredByUser(_ task: OrchestrationTask) -> Bool {
        task.snapshot.evidence.last?.reference == Self.orphanReference(task.id, Self.orphanRestoreReference)
    }

    private func hasOtherOpenTask(for task: OrchestrationTask) -> Bool {
        // Distinct document contracts may share a session and coexist with its native Goal.
        guard task.workflow?.document == nil, let session = task.owningSession?.sessionID else { return false }
        return state.tasks.contains {
            $0.id != task.id && !$0.isArchived && $0.workflow?.document == nil
                && $0.owningSession?.sessionID == session
        }
    }

    /// A session with a reversibly archived or parked task gets no new empty assignment: reopening restores it.
    public func hasOrphanArchive(for session: SessionID) -> Bool {
        parkedSessions.contains(session) || state.tasks.contains {
            $0.isArchived && $0.orphanArchive != nil && $0.owningSession?.sessionID == session
        }
    }

    static func orphanReference(_ id: OrchestrationTaskID, _ kind: String) -> String {
        "cockpit://tasks/\(id.rawValue.uuidString)/\(kind)"
    }

    private func persistOrphanChange(
        _ previous: OrchestrationState, changed: [OrchestrationTaskID], verb: String, actor: String,
        force: Bool = false,
    ) async -> [OrchestrationTaskID] {
        guard !changed.isEmpty || force else { return [] }
        generation += 1
        do {
            try await persist()
            OrchestrationLog.logger.notice(
                "orphaned tasks \(verb, privacy: .public) by \(actor, privacy: .public): \(changed.count)",
            )
            return changed
        } catch {
            restoreAfterFailedSave(previous)
            fail(error)
            return []
        }
    }
}
