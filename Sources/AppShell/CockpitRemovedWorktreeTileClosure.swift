import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// One worker session whose own worktree is gone, with what identifies its delegation.
@MainActor
struct RemovedWorktreeCandidate {
    let session: WorkspaceSession
    let link: WorkerLink?
    let delegationID: String
    var receipt: ExternalDelegationReceipt?
    let isExternal: Bool

    /// Its work is done, so a CLI still running there is no failure.
    var reported: Bool {
        link?.reported == true || CockpitRemovedWorktrees.isReportedExternalWorker(session, receipt: receipt)
    }
}

/// Which worker tiles lost their worktree, and the close of each tile (`CockpitRemovedWorktrees`).
extension CockpitRootView {
    /// Reads off the main thread (`ProjectReachability`) which workers' worktrees are gone. A reported
    /// worker closes as before; one that never reported closes only on a proven integration, and
    /// otherwise keeps its tile with branch, commit and the recovery path instead of "Fehler".
    /// TC#393: closed (hidden) worker sessions are read too, so a stopped session whose worktree went counts as
    /// orphaned (`removed`, its status and the closed-tile acceptance `worktreeGone`) instead of seemingly alive;
    /// only visible tiles are closed here.
    func closeWorkerTilesWithoutWorktree() async {
        var candidates = removedWorktreeCandidates()
        guard !candidates.isEmpty else { return }
        candidates = await withRemovedWorktreeReceipts(candidates)
        let existing = await ProjectReachability.existingPaths(Set(candidates.map(\.session.path)))
        let gone = candidates.filter { !existing.contains($0.session.path) }
        CockpitRemovedWorktrees.removed = Set(gone.map(\.session.id))
        CockpitRemovedWorktrees.reported = Set(gone.filter(\.reported).map(\.session.id))
        let open = Set(gone.map(\.session.id))
        CockpitRemovedWorktrees.missing = CockpitRemovedWorktrees.missing.filter { open.contains($0.key) }
        for candidate in gone where workspaceTiles.isVisible(candidate.session.id) {
            if candidate.reported {
                await closeReportedRemovedWorktree(candidate)
            } else {
                await settleUnreportedRemovedWorktree(candidate)
            }
        }
    }

    /// A link's own worktree always counts. Without a link, only the plan's `<repo>-<name>` sibling
    /// does; the project folder and every other checkout never do. Visible and closed tiles alike (TC#393).
    private func removedWorktreeCandidates() -> [RemovedWorktreeCandidate] {
        let links = CockpitWorkerLinks.shared.links
        return workspaceSessions.compactMap { session in
            let repository = workerRepository(session, link: links[session.id])
            if let link = links[session.id] {
                guard CockpitRemovedWorktrees.isOwnWorktree(session, link: link) else { return nil }
                return RemovedWorktreeCandidate(
                    session: session, link: link, delegationID: link.delegationID, isExternal: false,
                )
            }
            guard let id = CockpitRemovedWorktrees.delegationID(ofWorktree: session.path),
                  CockpitRemovedWorktrees.isWorkerWorktree(session, link: nil, repository: repository)
            else { return nil }
            return RemovedWorktreeCandidate(
                session: session, link: nil, delegationID: id, isExternal: true,
            )
        }
    }

    /// Receipts only for tiles without a link; read once per pass, off the main thread.
    private func withRemovedWorktreeReceipts(
        _ candidates: [RemovedWorktreeCandidate],
    ) async -> [RemovedWorktreeCandidate] {
        let ids = Set(candidates.filter(\.isExternal).map(\.delegationID))
        guard !ids.isEmpty else { return candidates }
        let inbox = DelegationInbox.standard
        let receipts = await Task.detached(priority: .utility) {
            ids.reduce(into: [String: ExternalDelegationReceipt]()) { $0[$1] = inbox.agentReceipt(id: $1) }
        }.value
        return candidates.map { candidate in
            guard candidate.isExternal, let receipt = receipts[candidate.delegationID] else { return candidate }
            var updated = candidate
            updated.receipt = receipt
            return updated
        }
    }

    func workerRepository(_ session: WorkspaceSession, link: WorkerLink?) -> String {
        let project = link?.projectID ?? session.projectID
        return projectController.projects.first { $0.id == project }?.canonicalPath ?? session.path
    }
}

/// One reported tile: what still holds it, then the close through the existing tile lifecycle.
extension CockpitRootView {
    private func closeReportedRemovedWorktree(_ candidate: RemovedWorktreeCandidate) async {
        let session = candidate.session
        if let link = candidate.link {
            await closeTileWithoutWorktree(session, worker: removedWorktreeWorker(session, link: link))
        } else if let receipt = candidate.receipt {
            let repository = externalWorkerRepository(receipt)
            await closeTileWithoutWorktree(session, worker: .init(
                delegationID: candidate.delegationID, reportedAt: receipt.report?.reportedAt,
                outcome: receipt.report.flatMap { DelegationOutcome(reported: $0.outcome) },
                branch: CockpitRemovedWorktrees.branch(ofWorktree: session.path, repository: repository),
                repository: repository, isExternal: true,
            ))
        }
    }

    func externalWorkerRepository(_ receipt: ExternalDelegationReceipt) -> String {
        CockpitRemovedWorktrees.repository(
            project: externalReportProject(receipt), in: projectController.projects, caller: receipt.workingDirectory,
        )
    }

    private func removedWorktreeWorker(_ session: WorkspaceSession, link: WorkerLink) -> RemovedWorktreeWorker {
        let project = link.projectID ?? session.projectID
        return .init(
            delegationID: link.delegationID, reportedAt: link.reportedAt, outcome: link.outcome,
            accepted: link.accepted == true, branch: link.branch,
            repository: projectController.projects.first { $0.id == project }?.canonicalPath,
        )
    }
}

/// One tile: what still holds it, then the close through the existing tile lifecycle.
extension CockpitRootView {
    private func closeTileWithoutWorktree(
        _ session: WorkspaceSession, worker: RemovedWorktreeWorker, now: Date = Date(),
    ) async {
        let id = worker.delegationID
        guard CockpitWorkerRetention.closeAttemptDue(id, now: now) else { return }
        if let hold = removedWorktreeHold(session, worker: worker, now: now) {
            return CockpitWorkerRetention.note(id, hold)
        }
        // Git and the receipt last: everything else would let the tile go.
        if let hold = await removedWorktreeResultHold(worker, now: now) {
            return CockpitWorkerRetention.note(id, hold)
        }
        guard !CockpitTypingLock.isHeld(session.id) else { return CockpitWorkerRetention.note(id, "Eingabe läuft") }
        do {
            if let hold = try await closeRemovedWorktreeTile(session, worker: worker) {
                CockpitWorkerRetention.closeAttempts[id] = now
                return CockpitWorkerRetention.note(id, hold)
            }
            CockpitRemovedWorktrees.removed.remove(session.id)
            CockpitRemovedWorktrees.reported.remove(session.id)
            // Past the result check a successful worker cleaned up. Its parent counts it as open until it is
            // accepted, and no later pass can read that from a branch without own commits or from none.
            if !worker.isExternal, worker.outcome == .success, !worker.accepted {
                CockpitWorkerLinks.shared.markAccepted(session.id)
            }
            CockpitOrchestrationLog.logger.notice("closed reported worker \(id, privacy: .public): worktree removed")
        } catch is CancellationError {
            CockpitWorkerRetention.closeAttempts[id] = now
            CockpitWorkerRetention.note(id, "Eingabe läuft oder Stopp aktiv")
        } catch {
            CockpitWorkerRetention.closeAttempts[id] = now
            CockpitWorkerRetention.note(id, "Schließen unbestätigt: \(error.localizedDescription)")
        }
    }

    /// Nil once the tile closed, else what kept it; each try records and rolls back a completion.
    private func closeRemovedWorktreeTile(
        _ session: WorkspaceSession, worker: RemovedWorktreeWorker,
    ) async throws -> String? {
        let allowed = { removedWorktreeHold(session, worker: worker, now: Date()) == nil }
        var hold: String? = "Eingabe läuft oder Stopp aktiv"
        try await CockpitTypingLock.tryRunToClose(session.id) {
            _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            guard allowed() else { return }
            // A live Codex original is read again: a failed read never means idle.
            if !session.isClaudeSession, !session.isOpenCodeSession,
               runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
                guard try await verifiedSessionIdle(session), allowed() else {
                    hold = CockpitWorkerRetention.idleUnconfirmed
                    return
                }
            }
            try await closeSessionTile(
                session, automatic: true, reason: "Worktree entfernt; Ergebnis gemeldet", stillAllowed: allowed,
            )
            hold = nil
        }
        return hold
    }

    /// What keeps a reported worker without worktree open, before Git; checked again right before the close.
    private func removedWorktreeHold(_ session: WorkspaceSession, worker: RemovedWorktreeWorker, now: Date) -> String? {
        let running = runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
        let status = sessionStatus(for: session)
        let delay = (orchestration?.state.settings ?? .init()).workerCloseDelay
        if let hold = CockpitRemovedWorktrees.hold(
            worker, resting: !running || CockpitUnansweredWorkers.rests(status),
            lastInput: lastWorkerInput(session.id), delay: delay, now: now,
        ) {
            return hold
        }
        // The goal cannot hold the tile: its worktree is gone, so nothing in it can still be finished.
        var facts = workerTileFacts(session, accepted: worker.accepted, goal: nil)
        facts.goal = .complete
        if let reason = CockpitWorkerRetirement.retentionReason(facts) {
            return reason
        }
        // A scope stop is no hold, as for an unanswered worker: it stopped a worker that is done anyway
        // (`CockpitTypingLock.tryRunToClose`).
        if let hold = CockpitFinishedWorkerClosure.protectedInputHold(
            session, stopped: CockpitGlobalStopPolicy.shared.isStopped, scopeStopped: false,
            userPaused: userPausedGoal(session), queuedInputs: CockpitWorkerLinks.shared.queuedInputs[session.id],
            receipts: NativeInstructionJournal.shared.records.values.map(\.receipt), reportedAt: worker.reportedAt,
        ) {
            return hold
        }
        if waitsForUser(session.id) || CockpitWorkerLinks.shared.approvals.contains(where: {
            $0.requester == session.id
        }) {
            return "offene Frage oder Freigabe"
        }
        if isReopenedWorkerProtected(session, link: CockpitWorkerLinks.shared.links[session.id]) {
            return "vom Nutzer wieder geöffnet"
        }
        if worker.isExternal, !CockpitFinishedWorkerClosure.externalReportSettled(
            session.id, in: CockpitLeadHandbackObservation.snapshot,
        ) {
            return "Rückgabe an den Lead offen"
        }
        return nil
    }

    /// The lead's objection and the result in Git. A hold stands for five minutes: this reads several refs.
    private func removedWorktreeResultHold(_ worker: RemovedWorktreeWorker, now: Date) async -> String? {
        let id = worker.delegationID
        if let last = CockpitWorkerRetention.removedChecks[id],
           now.timeIntervalSince(last.at) < CockpitWorkerRetention.goalReadInterval {
            return last.hold
        }
        let inbox = DelegationInbox.standard
        let decision = await Task.detached(priority: .utility) { inbox.sessionReceipt(id: id)?.cost?.leadDecision }
            .value
        let reviewed = CockpitLeadHandbackObservation.receipts.last { $0.delegationID == id }
        let objected = decision == "changesRequested" || reviewed?.decision?.outcome == .changesRequested
        let hold: String? = if objected {
            "Lead verlangt Änderungen"
        } else {
            await CockpitRemovedWorktrees.hold(
                after: CockpitRemovedWorktrees.result(
                    branch: worker.branch, repository: worker.repository, executor: CockpitGitWorkspace.executor,
                ), worker: worker,
            )
        }
        CockpitWorkerRetention.removedChecks[id] = hold.map { (at: now, hold: $0) }
        return hold
    }
}
