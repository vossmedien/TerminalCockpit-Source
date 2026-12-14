import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// One unreported tile: Git decides, never a guess. Integrated work closes; everything else stays.
extension CockpitRootView {
    func settleUnreportedRemovedWorktree(_ candidate: RemovedWorktreeCandidate) async {
        let session = candidate.session, id = candidate.delegationID
        let repository = workerRepository(session, link: candidate.link)
        // An external delegation's worker proves its branch through its own link (TC#125).
        let (branch, proven, startedAt) = ExternalWorkerLink.provenBranch(
            link: candidate.link, external: CockpitWorkerLinks.shared.externalLink(of: session.id, delegation: id),
            derived: CockpitRemovedWorktrees.branch(ofWorktree: session.path, repository: repository),
        )
        let worker = RemovedWorktreeWorker(
            delegationID: id, branch: branch, repository: repository, startedAt: startedAt,
            branchNameIsProven: proven,
        )
        guard CockpitWorkerRetention.closeAttemptDue(id, now: Date()) else { return }
        if let hold = unreportedRemovedWorktreeHold(session) {
            return CockpitWorkerRetention.note(id, hold)
        }
        guard !CockpitTypingLock.isHeld(session.id) else { return CockpitWorkerRetention.note(id, "Eingabe läuft") }
        let commit = await lastProvenCommit(id: id)
        let proof = await removedWorktreeProof(id: id, worker: worker, commit: commit)
        guard proof.isIntegrated else {
            CockpitRemovedWorktrees.missing[session.id] = .init(
                delegationID: id, branch: branch, commit: proof.commit ?? commit,
                hasNoOwnWork: proof.hasNoOwnWork, reason: proof.reason,
            )
            return CockpitWorkerRetention.note(id, "Ergebnis noch nicht integriert: \(proof.reason)")
        }
        do {
            try await closeIntegratedRemovedWorktree(session, worker: worker, proof: proof)
            CockpitRemovedWorktrees.missing[session.id] = nil
            CockpitRemovedWorktrees.removed.remove(session.id)
            CockpitOrchestrationLog.logger.notice(
                "closed integrated worker \(id, privacy: .public): worktree removed",
            )
        } catch is CancellationError {
            CockpitWorkerRetention.closeAttempts[id] = Date()
            CockpitWorkerRetention.note(id, "Eingabe läuft oder Stopp aktiv")
        } catch {
            CockpitWorkerRetention.closeAttempts[id] = Date()
            CockpitWorkerRetention.note(id, "Schließen unbestätigt: \(error.localizedDescription)")
        }
    }

    /// A missing worktree can hold no unfinished goal; every other guard keeps its tile as for a report.
    private func unreportedRemovedWorktreeHold(_ session: WorkspaceSession) -> String? {
        if runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
            return "Worker arbeitet oder wartet"
        }
        if tileHoldsUserFocus(session.id) {
            return "Kachel ist ausgewählt oder fokussiert"
        }
        if waitsForUser(session.id) || CockpitWorkerLinks.shared.approvals.contains(where: {
            $0.requester == session.id
        }) {
            return "offene Frage oder Freigabe"
        }
        if CockpitFinishedWorkerClosure.hasOpenChildren(session.id, links: CockpitWorkerLinks.shared.links) {
            return "eigene Worker sind noch offen"
        }
        var facts = workerTileFacts(session, accepted: false, goal: nil)
        // Without an orchestration there is no lead binding: the tile is no lead. An unloaded one
        // stays conservative and holds (`projectLeadClosureRole` answers `.unresolved`).
        facts.isLead = orchestration.map {
            $0.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id) != .nonLead
        } ?? false
        facts.goal = .complete
        return CockpitWorkerRetirement.retentionReason(facts)
    }

    /// The last commit a link, a handback or the completion book named; nil when nothing does.
    private func lastProvenCommit(id: String) async -> String? {
        if let revision = CockpitLeadHandbackObservation.receipts.last(where: { $0.delegationID == id })?
            .sourceRevision, GitWorkspaceParsing.objectID(revision) {
            return revision
        }
        guard let store = persistenceController.completionStore,
              let record = try? await store.completion(id: id),
              let revision = record.revision, GitWorkspaceParsing.objectID(revision) else { return nil }
        return revision
    }

    /// Git only on new facts: a negative answer stands for five minutes per worker.
    private func removedWorktreeProof(
        id: String, worker: RemovedWorktreeWorker, commit: String?,
    ) async -> WorktreeIntegrationProof {
        if let last = CockpitWorkerRetention.integrationChecks[id],
           Date().timeIntervalSince(last.at) < CockpitWorkerRetention.goalReadInterval {
            return last.proof
        }
        let proof = await CockpitRemovedWorktrees.integration(
            branch: worker.branch, commit: commit, repository: worker.repository,
            startedAt: worker.startedAt, branchNameIsProven: worker.branchNameIsProven,
            executor: CockpitGitWorkspace.executor,
        )
        CockpitWorkerRetention.integrationChecks[id] = (Date(), proof)
        return proof
    }

    private func closeIntegratedRemovedWorktree(
        _ session: WorkspaceSession, worker: RemovedWorktreeWorker, proof: WorktreeIntegrationProof,
    ) async throws {
        let record = CockpitCompletionRecords.integratedRemoval(
            session, delegationID: worker.delegationID, branch: worker.branch, commit: proof.commit,
            defaultBranch: proof.defaultBranch, origin: worker.isExternal ? "external-worker" : "lead-worker",
        )
        let stillAllowed: @MainActor () -> Bool = {
            workspaceTiles.isVisible(session.id) && !tileHoldsUserFocus(session.id)
                && workspaceSessions.first(where: { $0.id == session.id })?.path == session.path
        }
        try await CockpitTypingLock.tryRunToClose(session.id) {
            _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            guard stillAllowed() else { return }
            try await closeSessionTile(
                session, automatic: true, reason: record.closeReason, sessionRecord: record,
                stillAllowed: stillAllowed,
            )
        }
        guard !workspaceTiles.isVisible(session.id) else { return }
        await notifyIntegratedRemoval(worker: worker, proof: proof)
    }

    /// One factual end message for the lead or the orchestrator chat. The worker never reported; the
    /// integration is the Cockpit's finding, and the message names branch, commit and default branch.
    /// Seam with `CockpitDelegationTerminalOutcome` (session "Cockpit Defaults Größe"): the same
    /// `DelegationReport` transport and `CockpitWorkerLinks.finish` end the link; that rule owns the
    /// tile-less/unreported Ended decision, this one owns only the proven integration. No second
    /// report when the shared path already has one.
    func notifyIntegratedRemoval(
        worker: RemovedWorktreeWorker, proof: WorktreeIntegrationProof, inbox: DelegationInbox = .standard,
    ) async {
        // The inbox is files on disk: read and written off the main actor, as the shared ended path does.
        let hasReport = await Task.detached(priority: .utility) {
            CockpitDelegationTerminalOutcome.hasOriginalReport(worker.delegationID, in: inbox)
        }.value
        guard !hasReport else { return }
        let branch = worker.branch ?? String(localized: "unbekannt", bundle: .main)
        let commit = proof.commit.map { String($0.prefix(8)) } ?? String(localized: "unbekannt", bundle: .main)
        let main = proof.defaultBranch ?? String(localized: "den Default-Branch", bundle: .main)
        let summary = String(
            localized: """
            Worktree nach Integration entfernt: Branch \(branch) ist mit Commit \(commit) in \(main) enthalten. \
            Die Kachel wurde als integriert geschlossen; ein Workerbericht lag nicht vor.
            """,
            bundle: .main,
        )
        let report = DelegationReport(
            delegationID: worker.delegationID, summary: summary, outcome: .success, path: worker.repository,
        )
        let submitted = await Task.detached(priority: .utility) {
            do {
                try inbox.submit(report)
                return true
            } catch {
                return false
            }
        }.value
        guard submitted else {
            CockpitOrchestrationLog.logger.error(
                "integrated removal notice not persisted for \(worker.delegationID, privacy: .public)",
            )
            return
        }
        if let tile = CockpitWorkerLinks.shared.worker(for: worker.delegationID) {
            CockpitWorkerLinks.shared.finish(tile, outcome: .success)
        }
    }
}
