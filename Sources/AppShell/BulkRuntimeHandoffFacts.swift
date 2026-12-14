import CockpitInboxFeature
import CoreDomain
import Foundation
import GitWorkspaceAdapter
import OrchestrationFeature
import ProjectFeature
import SessionFeature

/// Pure parts of the open-work facts, shared with the cold archive's view of open work.
extension BulkRuntimeHandoffScope {
    /// Owners, linked and involved sessions of non-archived tasks, and owners of unfinished packages.
    static func ownsOpenTask(
        _ id: SessionID, tasks: [OrchestrationTask], packages: [OrchestrationWorkPackage],
    ) -> Bool {
        let named = tasks.contains { task in
            !task.isArchived && ([task.responsibleSession, task.workflow?.linkedSession].compactMap(\.self)
                + task.involvedSessions).contains { $0.sessionID == id }
        }
        // Integrated, verified and cancelled packages are done; a failed one may still need its owner.
        let done: Set<OrchestrationWorkPackageStatus> = [.integrated, .verified, .cancelled]
        return named || packages.contains { !done.contains($0.status) && $0.owner.sessionID == id }
    }

    /// A lead still owes this worker a decision: a report it has not accepted, whatever its outcome
    /// (TC#148 keeps such a lead's work open), or a delegation not yet released.
    static func leadAwaits(_ link: WorkerLink, accepted: Bool) -> Bool {
        !CockpitReleasedWorkers.isReleased(link, accepted: accepted) || (link.reported && link.accepted != true)
    }

    /// `git status --porcelain` of the tile's folder: nil when git could not run. A folder outside git
    /// has nothing a handover could list.
    static func worktreeChanged(exitStatus: Int32?, output: String) -> Bool {
        guard let exitStatus else { return true }
        return exitStatus == 0 && !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// The facts `BulkRuntimeHandoffScope` decides on: the same open work the cold archive keeps hot
/// (`CockpitSessionArchive`), read for one tile.
extension CockpitRootView {
    func bulkHandoffFacts(
        _ source: WorkspaceSession, current: SessionRuntimeTarget, target: SessionRuntimeTarget,
    ) -> BulkRuntimeHandoffScope.Facts {
        let id = source.id
        var facts = BulkRuntimeHandoffScope.Facts(kind: RuntimeSwitchKind(from: current, to: target))
        facts.boundLead = accountTransferLeadBinding(source) != nil
            || orchestration?.projectLeadClosureRole(projectID: source.projectID, sessionID: id) != .nonLead
        facts.leadKeepsThread = accountTransferLeadBinding(source) != nil && isRebindableClaudeLead(source)
            && BulkClosedSessionRetarget.keepsThread(current: current, target: target, claudeLead: true)
        facts.inputWaiting = limitSwitchInputWaiting(id) || hasOpenDialog(source)
        facts.openDelegation = hasOpenDelegation(source)
        let goals = CockpitRunningSessionMemory.goalsToResume().union(CockpitRunningSessionMemory.load())
        facts.goalRemembered = userPausedGoal(source) || goals.contains(id.rawValue)
            || CockpitRunningSessionMemory.pendingActiveGoals.contains(id) || CockpitClaudeGoals.goal(for: id) != nil
        facts.openTask = BulkRuntimeHandoffScope.ownsOpenTask(
            id, tasks: orchestration?.state.tasks ?? [], packages: orchestration?.state.workPackages ?? [],
        )
        facts.openChecklist = WorkerChecklistText.openSteps(SessionChecklistMonitor.shared.lists[id]) != nil
        facts.sleeping = CockpitResourceComposition.shared.sleeps[id] != nil
        return facts
    }

    /// Uncommitted changes the live handover would list (`RuntimeHandoffWorktree`); read only for a
    /// tile that is otherwise without open work.
    func bulkHandoffWorktreeChanged(_ source: WorkspaceSession) async -> Bool {
        let request = GitCommandRequest(
            directory: URL(fileURLWithPath: source.path),
            arguments: ["-c", "core.fsmonitor=false", "status", "--porcelain=v1"],
        )
        guard let result = try? await GitProcessExecutor().execute(request) else {
            return BulkRuntimeHandoffScope.worktreeChanged(exitStatus: nil, output: "")
        }
        return BulkRuntimeHandoffScope.worktreeChanged(
            // Output that is not UTF-8 still names something: counted as changed.
            exitStatus: result.status, output: String(bytes: result.stdout, encoding: .utf8) ?? "?",
        )
    }

    func bulkHandoffGoal(_ source: WorkspaceSession) async -> BulkRuntimeHandoffScope.Goal {
        guard source.threadID != nil else { return .none }
        do {
            return try await .init(state: runtimeHandoffGoal(source)?.state)
        } catch {
            return Self.isUnloadedThread(error) ? .unloaded : .unreadable
        }
    }

    /// Questions, waiting or queued inputs, unsent messages and drafts.
    private func hasOpenDialog(_ session: WorkspaceSession) -> Bool {
        let id = session.id
        return questionCenter.desk.contains { $0.sessionID == id }
            || questionCenter.waitingSessionIDs.contains(id)
            || ClaudeActivityMonitor.shared.attention[id]?.proseRequest != nil
            || ClaudeUnsentMessages.pending[id] != nil
            || CockpitWorkerLinks.shared.queuedInputs[id]?.isEmpty == false
            || CockpitChatDraftStore.hasDraft(session: id, account: session.accountID)
    }

    /// A worker whose delegation is not reported and released, a parent still waiting for one, an
    /// approval requester, an external or orchestrator worker and a worker awaiting its relaunch.
    private func hasOpenDelegation(_ session: WorkspaceSession) -> Bool {
        let links = CockpitWorkerLinks.shared, id = session.id
        if let own = links.links[id],
           !CockpitReleasedWorkers.isReleased(own, accepted: releasedWorkerAccepted(session, link: own)) {
            return true
        }
        return links.links.values.contains {
            $0.parent == id && BulkRuntimeHandoffScope.leadAwaits($0, accepted: $0.accepted == true)
        } || links.externalLinks[id] != nil || links.approvals.contains { $0.requester == id }
            || CockpitOrchestratorWorkers.all().values.contains { $0.tile == id.rawValue }
            || liveDefaultsSessions.awaitingRelaunch.contains(id)
    }
}
