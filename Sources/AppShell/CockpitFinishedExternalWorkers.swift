import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// External agents' workers have no worker link, so the lead's acceptance and closure never applied:
/// dawous 705795a7 (26.10.2026) merged and deployed, left its worktree for the Cockpit and stayed open.
/// A worker that reported success closes once it rests, its close delay passed, nothing waits for it and
/// its result is integrated (`GitIntegration`: the local default branch, and a project remote where there
/// is one); then its worktree and branch are retired like a lead's worker. Otherwise it stays and says why.
/// Resting is "bereit" as well as "fertig": the integration is its acceptance, and a worker switched to
/// another runtime has no native goal there to complete (dawous AA379A, 1714: merged, clean, "bereit").
/// Where nobody but the requester (`keep_acceptance`) or, without any project lead, the coordinator takes
/// the report, its delivery is the acceptance: the tile closes without the integration and keeps its
/// worktree for that acceptor (TC#61: four `projectx` workers stood on "bereit" until closed by hand).
extension CockpitRootView {
    func closeFinishedExternalWorkers(now: Date = Date()) async {
        let candidates = workspaceSessions.compactMap { session -> (WorkspaceSession, String)? in
            // A worker without worktree has its own rule (`closeWorkerTilesWithoutWorktree`).
            guard CockpitWorkerLinks.shared.links[session.id] == nil, workspaceTiles.isVisible(session.id),
                  !CockpitRemovedWorktrees.removed.contains(session.id),
                  let id = CockpitRemovedWorktrees.delegationID(ofWorktree: session.path) else { return nil }
            return (session, id)
        }
        CockpitGitWorkspace.watch(candidates.map(\.0.path), for: "external-workers")
        CockpitWorkerRetention.externalGitHolds.retain(Set(candidates.map(\.1)))
        guard !candidates.isEmpty else { return }
        let ids = Set(candidates.map(\.1))
        let receipts = await Task.detached(priority: .utility) {
            ids.reduce(into: [String: ExternalDelegationReceipt]()) {
                $0[$1] = DelegationInbox.standard.agentReceipt(id: $1)
            }
        }.value
        let delay = (orchestration?.state.settings ?? .init()).workerCloseDelay
        for (session, id) in candidates {
            guard let receipt = receipts[id], CockpitRemovedWorktrees.isReportedExternalWorker(
                session,
                receipt: receipt,
            ), let report = receipt.report else { continue }
            guard DelegationOutcome(reported: report.outcome) == .success else {
                CockpitWorkerRetention.note(id, "Bericht ohne Erfolg (\(report.outcome))")
                continue
            }
            let closesAt = report.reportedAt.addingTimeInterval(delay)
            guard now >= closesAt else {
                CockpitWorkerRetention.note(id, "Frist bis \(closesAt.formatted(date: .omitted, time: .shortened))")
                continue
            }
            if let hold = holdBeforeClosing(session, reportedAt: report.reportedAt) {
                CockpitWorkerRetention.note(id, hold)
                continue
            }
            await closeFinishedExternalWorker(
                session, delegationID: id, repository: externalWorkerRepository(receipt),
                reportedAt: report.reportedAt,
                accepted: acceptedWithoutIntegration(receipt),
            )
        }
    }

    /// What keeps a reported worker open before Git is read, or nil.
    private func holdBeforeClosing(_ session: WorkspaceSession, reportedAt: Date) -> String? {
        guard let current = workspaceSessions.first(where: { $0.id == session.id }), current.path == session.path
        else { return "Kachel geändert" }
        let status = sessionStatus(for: current)
        guard Self.rests(status) else { return "Status \(status.title)" }
        return finishedWorkerHold(current, link: nil, status: status, externalReportedAt: reportedAt)
    }

    static func rests(_ status: SessionStatus) -> Bool {
        status == .done || status == .ready
    }

    private func acceptedWithoutIntegration(_ receipt: ExternalDelegationReceipt) -> Bool {
        let leadPresence = externalReportProject(receipt).flatMap { orchestration?.projectLeadPresence(for: $0) }
        return Self.acceptedWithoutIntegration(receipt, leadPresence: leadPresence)
    }

    /// A successful report whose acceptor is not the project's lead: the requester itself
    /// (`keep_acceptance`), or the coordinator in a project without any lead (`leadPresence` false; nil
    /// while the bindings are unknown). Older receipts without `requesterAccepts` count by their project;
    /// a report the lead was asked to accept (`leadAskedAt`) stays the lead's, even if its binding went.
    nonisolated static func acceptedWithoutIntegration(
        _ receipt: ExternalDelegationReceipt, leadPresence: Bool?,
    ) -> Bool {
        guard let report = receipt.report, DelegationOutcome(reported: report.outcome) == .success else {
            return false
        }
        return receipt.requesterAccepts == true || (leadPresence == false && receipt.leadAskedAt == nil)
    }

    private func closeFinishedExternalWorker(
        _ session: WorkspaceSession,
        delegationID: String,
        repository: String,
        reportedAt: Date,
        accepted: Bool,
    ) async {
        // Integrated, the worktree retires; accepted elsewhere, it stays for its acceptor.
        let branch = await externalWorkerIntegratedBranch(
            session, delegationID: delegationID, repository: repository,
        )
        guard branch != nil || accepted else { return }
        var closed = false
        do {
            try await CockpitTypingLock.tryRun(session.id) {
                let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
                // Checked again right before the close, after the completion record was saved.
                let mayCloseNow = {
                    let status = sessionStatus(for: session)
                    return (try? CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)) != nil
                        && Self.rests(status) && finishedWorkerHold(
                            session, link: nil, holdingTypingLock: true, status: status,
                            externalReportedAt: reportedAt,
                        ) == nil
                }
                guard mayCloseNow() else { return }
                try await closeSessionTile(
                    session, automatic: true,
                    reason: branch == nil ? "Rückgabe übernommen; Schließfrist abgelaufen"
                        : "Extern integriert; Schließfrist abgelaufen",
                    stillAllowed: mayCloseNow,
                )
                closed = true
            }
        } catch {
            return CockpitWorkerRetention.note(delegationID, "Schließen unbestätigt: \(error.localizedDescription)")
        }
        guard closed else {
            let hold = finishedWorkerHold(session, link: nil, externalReportedAt: reportedAt)
            return CockpitWorkerRetention.note(delegationID, hold ?? "Eingabe läuft oder Stopp aktiv")
        }
        CockpitOrchestrationLog.logger.notice("closed finished external worker \(delegationID, privacy: .public)")
        guard let branch else { return }
        await retireWorktree(
            session, delegationID: delegationID, repository: repository, worktree: session.path, branch: branch,
        )
    }

    /// The clean worktree's branch once its head is integrated, else nil with the hold noted. A hold stays
    /// without Git while worktree and repository are unchanged, at most ten minutes (the remote may move):
    /// build 1898 read every waiting worker's worktree and remote every 10 s.
    private func externalWorkerIntegratedBranch(
        _ session: WorkspaceSession, delegationID: String, repository: String,
    ) async -> String? {
        let stamp = CockpitGitWorkspace.stamp(of: session.path), now = Date()
        if let hold = CockpitWorkerRetention.externalGitHolds.answer(for: delegationID, stamp: stamp, now: now) {
            CockpitWorkerRetention.note(delegationID, hold)
            return nil
        }
        let hold = { (reason: String) -> String? in
            CockpitWorkerRetention.externalGitHolds.record(reason, for: delegationID, stamp: stamp, at: now)
            CockpitWorkerRetention.note(delegationID, reason)
            return nil
        }
        let service = GitWorkspaceService(executor: CockpitGitWorkspace.executor)
        // Unreadable is no answer: read again on the next pass.
        guard let checkout = try? await service.inspect(URL(fileURLWithPath: session.path)) else {
            CockpitWorkerRetention.note(delegationID, "Worktree nicht sauber")
            return nil
        }
        guard checkout.isClean, let branch = checkout.branch else { return hold("Worktree nicht sauber") }
        if let gap = await GitIntegration.gap(
            revision: checkout.head, repository: URL(fileURLWithPath: repository),
            executor: CockpitGitWorkspace.executor,
        ) {
            guard !gap.hasPrefix(GitIntegration.failurePrefix) else {
                CockpitWorkerRetention.note(delegationID, gap)
                return nil
            }
            return hold(gap)
        }
        CockpitWorkerRetention.externalGitHolds.forget(delegationID)
        return branch
    }

    /// A worker closed before its push (accepted by the lead) keeps its worktree until the push is in;
    /// then this retires it. An aborted, failed or timed-out worker's closed tile retires it too (#104):
    /// `GitWorktrees.removeIfUntouched` still keeps any worktree with own commits or changes.
    /// At most every ten minutes per worker: the check reads the remote.
    func retireClosedWorkerWorktrees(now: Date = Date()) async {
        for session in allWorkspaceSessions where !workspaceTiles.isVisible(session.id) {
            guard let link = CockpitWorkerLinks.shared.links[session.id], link.reported,
                  link.accepted == true || CockpitWorkerRetirement.endedWithoutResult(link),
                  let worktree = link.worktree,
                  now.timeIntervalSince(CockpitWorkerRetention.retireAttempts[link.delegationID] ?? .distantPast)
                  >= CockpitWorkerRetention.retireRetry,
                  await GitWorktrees.exists(worktree) else { continue }
            CockpitWorkerRetention.retireAttempts[link.delegationID] = now
            await retireWorkerWorktree(session, link: link)
        }
    }
}
