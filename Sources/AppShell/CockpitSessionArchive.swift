import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import Synchronization

/// The in-memory archive of closed, ended tiles (perf-1981 fix 3, decision 20.11.2026): they leave the
/// hot `workspaceSessions` every slot, projection and view iterates, and stay persisted, listed under
/// closed tiles and reopenable. The rule is `SessionArchiveRule`; this file gathers its inputs once per
/// pass, plans the moves and keeps the counts for the `perf-rates` line.
enum CockpitSessionArchive {
    /// What one pass knows; every set is read once, never per session.
    struct Inputs {
        var closedTiles: Set<SessionID> = []
        var closedAt: [SessionID: Date] = [:]
        var running: Set<SessionID> = []
        var restoring: Set<SessionID> = []
        var openTask: Set<SessionID> = []
        var openGoal: Set<SessionID> = []
        var openDelegation: Set<SessionID> = []
        var openDialog: Set<SessionID> = []
        var leads: Set<SessionID> = []
        var orchestrators: Set<SessionID> = []
        var chats: Set<SessionID> = []

        func candidate(_ id: SessionID) -> SessionArchiveCandidate {
            SessionArchiveCandidate(
                tileClosed: closedTiles.contains(id), processRunning: running.contains(id),
                restoring: restoring.contains(id), closedAt: closedAt[id], hasOpenTask: openTask.contains(id),
                hasOpenGoal: openGoal.contains(id), hasOpenDelegation: openDelegation.contains(id),
                hasOpenDialog: openDialog.contains(id), isLead: leads.contains(id),
                isOrchestrator: orchestrators.contains(id), isChat: chats.contains(id),
            )
        }
    }

    /// How long a revived session stays hot before the pass may archive it again: long enough for the
    /// operation that revived it (reopen, project move, account or runtime switch) to finish.
    static let revivedGrace: TimeInterval = 30 * 60

    struct Plan: Equatable {
        var archive: Set<SessionID> = []
        var revive: Set<SessionID> = []
    }

    struct Counts: Equatable {
        var hot = 0
        var archived = 0
    }

    /// Hot sessions the rule archives, and archived ones that something needs again.
    static func plan(
        hot: [WorkspaceSession], archived: [WorkspaceSession], inputs: Inputs, now: Date,
    ) -> Plan {
        var plan = Plan()
        for session in hot where SessionArchiveRule.decide(inputs.candidate(session.id), now: now) == .archive {
            plan.archive.insert(session.id)
        }
        for session in archived where SessionArchiveRule.decide(inputs.candidate(session.id), now: now) != .archive {
            plan.revive.insert(session.id)
        }
        return plan
    }

    private static let current = Mutex(Counts())

    static func record(_ counts: Counts) {
        current.withLock { $0 = counts }
    }

    static var counts: Counts {
        current.withLock { $0 }
    }

    /// ` sessions=hot:230,archived:845` for the `perf-rates` line; empty before the first pass.
    static func windowField() -> String {
        let counts = counts
        guard counts.hot + counts.archived > 0 else { return "" }
        return " sessions=hot:\(counts.hot),archived:\(counts.archived)"
    }
}

extension CockpitRootView {
    /// Housekeeping step: archives closed, ended tiles without open work and brings back archived ones
    /// that something needs again. Moves only; nothing is deleted or written.
    func archiveIdleClosedSessions(now: Date = Date()) {
        // Before the orchestration loaded, every lead role is unresolved, so nothing is archived.
        guard didBootstrapWorkspace, isPrimaryWindow, let orchestration else { return }
        let inputs = sessionArchiveInputs(orchestration: orchestration)
        let plan = CockpitSessionArchive.plan(
            hot: workspaceSessions, archived: windowRegistry.archivedSessions, inputs: inputs, now: now,
        )
        let revived = windowRegistry.unarchive(plan.revive)
        let archived = windowRegistry.archive(plan.archive)
        CockpitSessionArchive.record(.init(
            hot: workspaceSessions.count, archived: windowRegistry.archivedSessions.count,
        ))
        guard archived + revived > 0 else { return }
        let hot = workspaceSessions.count
        let cold = windowRegistry.archivedSessions.count
        CockpitOrchestrationLog.logger.notice("""
        session archive: \(archived, privacy: .public) archived, \(revived, privacy: .public) back; \
        hot \(hot, privacy: .public), archived \(cold, privacy: .public)
        """)
    }

    /// The session among hot and archived ones; an archived match comes back hot before it is returned,
    /// so the caller's later lookups in `workspaceSessions` find it.
    func revivedSession(where matches: (WorkspaceSession) -> Bool) -> WorkspaceSession? {
        if let session = workspaceSessions.first(where: matches) {
            return session
        }
        guard let session = windowRegistry.archivedSessions.first(where: matches) else { return nil }
        windowRegistry.unarchive([session.id])
        return session
    }

    /// Archived ones count: absence from the hot list never means the session is gone.
    func isWorkspaceSession(_ id: SessionID) -> Bool {
        allWorkspaceSessions.contains { $0.id == id }
    }

    /// Archived sessions among `ids` (closed, ended tiles in an operation's scope) come back hot first.
    func revivedIDs(_ ids: [SessionID]) -> [SessionID] {
        windowRegistry.unarchive(Set(ids))
        return ids
    }

    private func sessionArchiveInputs(orchestration: OrchestrationController) -> CockpitSessionArchive.Inputs {
        var inputs = CockpitSessionArchive.Inputs()
        let closed = workspaceTiles.tiles.filter { $0.visibility == .closed }
        inputs.closedTiles = Set(closed.map(\.sessionID))
        let recorded = CockpitClosedTiles.closedDates()
        for tile in closed {
            inputs.closedAt[tile.sessionID] = recorded[tile.sessionID.rawValue.uuidString] ?? tile.updatedAt
        }
        addClosedSessionFacts(to: &inputs, orchestration: orchestration)
        inputs.restoring.formUnion(
            windowRegistry.recentlyRevived(now: Date(), grace: CockpitSessionArchive.revivedGrace),
        )
        inputs.openTask = openTaskSessions(orchestration)
        inputs.openGoal.formUnion(CockpitRunningSessionMemory.goalsToResume().map(SessionID.init(rawValue:)))
        inputs.openGoal.formUnion(CockpitRunningSessionMemory.pendingActiveGoals)
        inputs.openGoal.formUnion(CockpitRunningSessionMemory.load().map(SessionID.init(rawValue:)))
        inputs.openDelegation.formUnion(openDelegationSessions())
        inputs.openDialog.formUnion(openDialogSessions())
        return inputs
    }

    /// What each closed session itself says: process, operations under way, role, goal hold, draft, link.
    private func addClosedSessionFacts(
        to inputs: inout CockpitSessionArchive.Inputs, orchestration: OrchestrationController,
    ) {
        let orchestratorThread = orchestration.state.settings.orchestratorThreadID
        for session in allWorkspaceSessions where inputs.closedTiles.contains(session.id) {
            if runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
                inputs.running.insert(session.id)
            }
            // Restored closed tiles keep `.pending` until reopened; only an operation under way counts.
            if CockpitRestoreInFlight.sessions.contains(session.id)
                || CockpitSessionReopenControl.openingTargets[session.id] != nil
                || CockpitNativeThreadMutation.isInProgress(session.id)
                || CockpitRuntimeSwitchTransactions.live.contains(session.id)
                || CockpitRuntimeSwitchTransactions.held.contains(session.id) {
                inputs.restoring.insert(session.id)
            }
            if orchestration.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id) != .nonLead {
                inputs.leads.insert(session.id)
            }
            if let orchestratorThread, session.threadID == orchestratorThread {
                inputs.orchestrators.insert(session.id)
            }
            if isChat(session) {
                inputs.chats.insert(session.id)
            }
            if userPausedGoal(session) {
                inputs.openGoal.insert(session.id)
            }
            if CockpitChatDraftStore.hasDraft(session: session.id, account: session.accountID) {
                inputs.openDialog.insert(session.id)
            }
            if let link = CockpitWorkerLinks.shared.links[session.id],
               !CockpitReleasedWorkers.isReleased(link, accepted: releasedWorkerAccepted(session, link: link)) {
                inputs.openDelegation.insert(session.id)
            }
        }
    }

    /// Owners, linked and involved sessions of non-archived tasks, and owners of unfinished work packages.
    private func openTaskSessions(_ orchestration: OrchestrationController) -> Set<SessionID> {
        var sessions = Set<SessionID>()
        for task in orchestration.state.tasks where !task.isArchived {
            if let owner = task.responsibleSession?.sessionID {
                sessions.insert(owner)
            }
            if let linked = task.workflow?.linkedSession?.sessionID {
                sessions.insert(linked)
            }
            sessions.formUnion(task.involvedSessions.map(\.sessionID))
        }
        // Integrated, verified and cancelled packages are done; a failed one may still need its owner.
        let done: Set<OrchestrationWorkPackageStatus> = [.integrated, .verified, .cancelled]
        sessions.formUnion(orchestration.state.workPackages.filter { !done.contains($0.status) }.map(\.owner.sessionID))
        return sessions
    }

    /// Parents of workers whose delegation is not reported and released, requesters of pending
    /// approvals, external and orchestrator workers and workers a lost-worker pass may start again. The worker side of
    /// a link is judged per session above, with the lead's accepted handback.
    private func openDelegationSessions() -> Set<SessionID> {
        let links = CockpitWorkerLinks.shared
        var sessions = Set<SessionID>()
        for link in links.links.values where !CockpitReleasedWorkers.isReleased(link, accepted: link.accepted == true) {
            sessions.insert(link.parent)
        }
        sessions.formUnion(links.externalLinks.keys)
        sessions.formUnion(CockpitOrchestratorWorkers.all().values.compactMap {
            $0.tile.map(SessionID.init(rawValue:))
        })
        sessions.formUnion(links.approvals.map(\.requester))
        sessions.formUnion(liveDefaultsSessions.awaitingRelaunch)
        return sessions
    }

    /// Questions (permissions included), sessions awaiting input, queued inputs, unsent messages and
    /// native deliveries still on their way.
    private func openDialogSessions() -> Set<SessionID> {
        var sessions = Set(questionCenter.desk.map(\.sessionID))
        sessions.formUnion(questionCenter.waitingSessionIDs)
        sessions.formUnion(ClaudeActivityMonitor.shared.attention.filter { $0.value.proseRequest != nil }.keys)
        sessions.formUnion(CockpitWorkerLinks.shared.queuedInputs.filter { !$0.value.isEmpty }.keys)
        for id in Array(ClaudeUnsentMessages.pending.keys) where unsentMessageHold(id) != nil {
            sessions.insert(id)
        }
        let links = CockpitWorkerLinks.shared.links
        let now = Date()
        for record in NativeInstructionJournal.shared.records.values {
            let target = record.receipt.target.sessionID
            if CockpitFinishedWorkerClosure.deliveryHolds(
                record.receipt, reportedAt: links[target]?.reportedAt, now: now,
            ) {
                sessions.insert(target)
            }
        }
        return sessions
    }
}
