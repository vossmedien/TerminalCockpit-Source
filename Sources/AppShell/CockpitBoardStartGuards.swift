import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

extension CockpitBoardStart {
    /// Inputs for one board start, grouped so the start path stays within the lint parameter ceiling. Project
    /// stop, board-start pause and writer file lock are the one guard's (`CockpitBoardStartGuard`, TC#303).
    @MainActor
    struct Environment {
        var guardrails: CockpitBoardStartGuard
        var inbox: DelegationInbox
        var entries: [BoardOverviewEntry]
        var stopped: Bool
        var openSessions: Set<String>

        var folders: [String] {
            guardrails.folders
        }
    }

    /// Read-only external passes (`board-intake` or explicitly read-only briefs) neither write repository
    /// files nor collide with writing workers.
    nonisolated static func isReadOnlyExternal(agentID: String?, delegationID: String, task: String) -> Bool {
        agentID?.caseInsensitiveCompare(CockpitBoardIntakeRun.agentID) == .orderedSame
            || delegationID.hasPrefix("board-intake-")
            || WorkerBrief.explicitlyReadOnly(task: task)
    }

    /// Writer overlap check for an external or board-started writing worker against live and journal claims
    /// of the same project. Only this external delegation's own unparented claim is excluded on recheck;
    /// every parented worker, other external worker and reserved placeholder keeps blocking.
    static func externalWriterOverlap(
        ownedFiles: [String], delegation: String, writers: [WorkerAdmission.Running], project: String,
        session: (String) -> SessionID?,
    ) -> OrchestratorActionError? {
        let running = writers.filter { claim in
            guard !claim.reserved, claim.parent == nil else { return true }
            return delegation.isEmpty
                || claim.delegationID != delegation && claim.delegationID != "worker-handoff:" + delegation
        }
        guard case let .overlaps(other, files) = WorkerAdmission.check(
            ownedFiles: ownedFiles, inWorktree: true, running: running,
        ) else { return nil }
        return CockpitRootView.overlapRejection(other, files, writers: running, project: project, session: session)
    }
}

extension CockpitRootView {
    /// The handler the situation view calls; the board adapter exists only with a valid `board.json`.
    func startBoardIssue(_ entry: BoardOverviewEntry) async -> CockpitBoardStartOutcome {
        guard let adapter = CockpitBoardComposition.shared.connectedAdapter else {
            return .refused(String(localized: "Noch kein Board angebunden", bundle: .main))
        }
        let environment = CockpitBoardStart.Environment(
            guardrails: boardStartGuard(), inbox: .standard,
            entries: CockpitBoardOverviewSource.shared.entries,
            stopped: CockpitGlobalStopPolicy.shared.isStopped,
            // A closed tile stays in `workspaceSessions` for its retention; `openSessions()` leaves it out.
            openSessions: Set(openSessions().map { $0.id.rawValue.uuidString.lowercased() }),
        )
        let outcome = await CockpitBoardStart.start(
            entry, adapter: adapter, environment: environment,
            delegations: { CockpitBoardDelegations(inbox: .standard, folder: $0, body: $1) },
        )
        if outcome == .started {
            await CockpitBoardComposition.shared.tick()
        }
        return outcome
    }

    /// Records the external worker link with its owned files and read-only status (TC#125, TC#303).
    func linkExternalWorker(
        _ worker: SessionID, action: OrchestratorAction, request: DelegationRequest,
        delegation: String, project: ProjectID,
    ) {
        let readOnly = CockpitBoardStart.isReadOnlyExternal(
            agentID: request.externalAgentID, delegationID: delegation, task: request.task,
        )
        if let link = ExternalWorkerLink.started(
            worker, delegation: delegation, project: project, records: CockpitOrchestratorWorkers.all(),
            ownedFiles: action.contract?.ownedFiles, readOnly: readOnly,
        ) {
            CockpitWorkerLinks.shared.linkExternal(worker, link)
        }
    }

    /// Whether a board repository's cached project currently has an active project stop (no disk I/O).
    func isBoardRepositoryStopped(_ repository: String) -> Bool {
        guard let project = CockpitBoardRepositorySync.shared.cachedProject(for: repository) else { return false }
        return CockpitScopeStopLatch.shared.isStopped(project: project.id)
    }

    /// Live writer claims held by writing external workers (e.g. `board-start` or external `cockpit_delegate`),
    /// released by the same `WriterClaimRelease` rules as linked workers.
    func externalLiveWriterClaims(
        in project: ProjectID, open: Set<SessionID>, now: Date, inbox: DelegationInbox, latch: CockpitScopeStopLatch,
    ) -> [WorkerAdmission.Running] {
        CockpitWorkerLinks.shared.externalLinks.compactMap { session, link in
            guard open.contains(session), link.projectID == project, link.readOnly != true else { return nil }
            let facts = writerClaimFacts(session, delegation: link.delegationID, now: now, inbox: inbox, latch: latch)
            guard WriterClaimRelease.reason(facts, now: now) == nil else { return nil }
            return WorkerAdmission.Running(delegationID: link.delegationID, ownedFiles: link.ownedFiles ?? [])
        }
    }

    /// All active writer claims of `project` (live linked/external workers + active journal launches).
    func externalWriterClaims(in project: ProjectID) -> [WorkerAdmission.Running] {
        let live = liveWriterClaims(in: project)
        let records = NativeInstructionJournal.shared.records
        let launches = Self.journalWriterClaims(records.values, project: project.rawValue, excluding: "").map { claim in
            var claim = claim
            claim.parent = records[claim.delegationID]?.receipt.launchPlan?.parentSessionID
            return claim
        }.filter { !launchClaimEnded($0.delegationID) }
        return live + launches
    }

    /// Writer overlap check for external and board-started worktree workers at planning and launch time.
    func admitExternalWriter(
        _ action: OrchestratorAction, project: PersistedProject, delegation: String,
    ) throws {
        guard action.worktree == true,
              !CockpitBoardStart.isReadOnlyExternal(agentID: nil, delegationID: delegation, task: action.task ?? "")
        else { return }
        if let error = externalWriterOverlapError(
            ownedFiles: action.contract?.ownedFiles ?? [], delegation: delegation, project: project,
        ) {
            throw error
        }
    }

    /// Checks external writer overlap during `planExternalDelegation`, waiting briefly for unread host
    /// process evidence so stale claims are settled rather than misjudged.
    func checkExternalWriterAdmission(
        _ action: OrchestratorAction, request: DelegationRequest, project: PersistedProject,
    ) async throws {
        guard action.worktree == true,
              !CockpitBoardStart.isReadOnlyExternal(
                  agentID: request.externalAgentID, delegationID: request.id, task: request.task,
              ) else { return }
        for _ in 0 ..< 3 {
            guard externalWriterOverlapError(
                ownedFiles: action.contract?.ownedFiles ?? [], delegation: request.id, project: project,
            ) != nil, CockpitWriterClaimObservation.evidencePending else { break }
            await CockpitWriterClaimObservation.awaitRead()
        }
        if let error = externalWriterOverlapError(
            ownedFiles: action.contract?.ownedFiles ?? [], delegation: request.id, project: project,
        ) {
            throw error
        }
    }

    private func externalWriterOverlapError(
        ownedFiles: [String], delegation: String, project: PersistedProject,
    ) -> OrchestratorActionError? {
        let writers = externalWriterClaims(in: project.id)
        return CockpitBoardStart.externalWriterOverlap(
            ownedFiles: ownedFiles, delegation: delegation, writers: writers, project: project.name,
            session: externalWriterSession,
        )
    }

    /// The session behind a writer claim: linked worker, external link or journal launch.
    func externalWriterSession(_ id: String) -> SessionID? {
        CockpitWorkerLinks.shared.worker(for: id)
            ?? CockpitWorkerLinks.shared.externalLinks.first { $0.value.delegationID == id }?.key
            ?? NativeInstructionJournal.shared.records[id]?.receipt.target.sessionID
    }
}
