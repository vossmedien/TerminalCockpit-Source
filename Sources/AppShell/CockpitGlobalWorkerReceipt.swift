import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// A worker without a parent reports with the `delegation_id` its brief names; the helper accepts that
/// report only from the session a receipt binds (ADR 0045). The coordinator's start wrote no receipt,
/// so such a worker could never hand back (TC-SENDER-FOREIGN-01). A chat reports into the chat without
/// a once-only receipt, and a binding without a journal handoff or provable report history is never
/// delivered, so neither gets one. Its follow-ups go to the coordinator's chat, not a project lead.
@MainActor
enum CockpitGlobalWorkerReceipt {
    /// Workers started before the fix whose tile is still open are bound once per app run; older
    /// records stay untouched, their work is long settled.
    static let backfillAge: TimeInterval = 3 * 24 * 60 * 60
    private static var backfilled: Set<String> = []

    /// Only a journal-bound start (`handoff`) can hand its report on (`deliverGlobalWorkerReport`).
    static func needsReceipt(_ worker: OrchestratorWorker) -> Bool {
        worker.isChat != true && worker.retainsPendingReportHistory == true && worker.tile != nil
            && worker.handoff != nil
    }

    /// A session receipt nobody asked for whose worker the coordinator started itself. The worker
    /// record goes once its end was announced; the journal's parent-less launch plan stays.
    static func isCoordinatorOwned(
        _ receipt: ExternalDelegationReceipt, workers: [String: OrchestratorWorker] = CockpitOrchestratorWorkers.all(),
        launch: NativeInstructionReceipt? = nil,
    ) -> Bool {
        guard receipt.externalAgentID.isEmpty, receipt.requesterSessionID == nil else { return false }
        let worker = receipt.sessionID?.lowercased()
        if workers[receipt.id].map({ $0.tile?.uuidString.lowercased() == worker }) == true {
            return true
        }
        let launch = launch ?? NativeInstructionJournal.shared.records["worker-handoff:" + receipt.id]?.receipt
        guard let launch, let plan = launch.launchPlan else { return false }
        return plan.parentSessionID == nil && launch.target.sessionID.rawValue.uuidString.lowercased() == worker
    }

    @discardableResult
    static func bind(
        _ worker: OrchestratorWorker, delegation: String, projectID: ProjectID?, goal: String?,
        in inbox: DelegationInbox = .standard,
    ) -> Bool {
        guard needsReceipt(worker), let tile = worker.tile else { return false }
        do {
            let bound = try inbox.bindGlobalWorker(
                id: delegation, sessionID: tile.uuidString, projectID: projectID?.rawValue.uuidString,
                workingDirectory: worker.worktree, provider: worker.provider, goal: goal,
            )
            if bound {
                CockpitOrchestrationLog.logger.notice("delegation \(delegation, privacy: .public) worker receipt bound")
            }
            return bound
        } catch {
            CockpitOrchestrationLog.logger.error(
                "delegation \(delegation, privacy: .public) worker receipt not written: \(error, privacy: .public)",
            )
            return false
        }
    }

    /// The still open workers among `workers` that need their missing receipt, each once per run.
    static func backfillCandidates(
        _ workers: [String: OrchestratorWorker], openTiles: Set<SessionID>, now: Date = Date(),
    ) -> [(delegation: String, worker: OrchestratorWorker)] {
        workers.compactMap { delegation, worker in
            guard needsReceipt(worker), let tile = worker.tile, openTiles.contains(SessionID(rawValue: tile)),
                  let startedAt = worker.startedAt, now.timeIntervalSince(startedAt) <= backfillAge,
                  !backfilled.contains(delegation) else { return nil }
            return (delegation, worker)
        }
    }

    static func noteBackfilled(_ delegation: String) {
        backfilled.insert(delegation)
    }
}

extension CockpitRootView {
    /// Binds the open workers started before their start wrote a receipt (e.g. LUVO-DIM-01).
    func bindOpenGlobalWorkerReceipts() {
        guard didBootstrapWorkspace, isPrimaryWindow else { return }
        let sessions = Dictionary(workspaceSessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let candidates = CockpitGlobalWorkerReceipt.backfillCandidates(
            CockpitOrchestratorWorkers.all(), openTiles: Set(sessions.keys),
        )
        for (delegation, worker) in candidates {
            CockpitGlobalWorkerReceipt.noteBackfilled(delegation)
            let project = worker.tile.flatMap { sessions[SessionID(rawValue: $0)]?.projectID }
            CockpitGlobalWorkerReceipt.bind(
                worker, delegation: delegation, projectID: project, goal: worker.handoff?.goal,
            )
        }
    }
}

/// A lead's own worker that was stopped before it reported. Nothing ended its delegation: the receipt
/// stayed `started`, its files stayed claimed and its tile could not be closed (vsmBooking 46FA28DA,
/// 9.11.2026). The automatic end report (`CockpitUnansweredWorkers`) never came for a worker that had
/// been asked for its report: that request counts as input still owed to it, for good once it is stopped.
/// The lead's confirmed stop or close is the decision, so it writes the worker's one end report into the
/// normal report path. Workers stopped before this rule are settled by their lead's next stop or close, or
/// by the receipt pass once the tiles are restored (`CockpitDelegationStates`, TC#125), never by a sweep at
/// launch: a launch knows no process state yet. Only a confirmed session stop counts there; an inactivity,
/// project or global stop ends nothing.
enum CockpitStoppedWorkerReceipt {
    /// What the worker's branch holds that no other local branch has, and whether its worktree is dirty.
    struct OwnWork: Equatable {
        var commits: Int
        var tip: String
        var uncommitted: Bool
    }

    static let closeReason = "Vom Lead gestoppt und über cockpit_session_stop geschlossen"
    static let stopDetail = " Unreported own worker: one abort report written, which ends its delegation and "
        + "its file claims; branch and worktree untouched. close_tile is allowed now."

    /// Rights as the stop rule: the worker's own lead, also through a worker in between. Only a linked
    /// worker without a report that rests under its restart lock with no process.
    static func applies(
        to worker: SessionID, lead: SessionID?, links: [SessionID: WorkerLink], scopeStopped: Bool,
        processRunning: Bool,
    ) -> Bool {
        guard let lead, lead != worker, links[worker]?.reported == false, scopeStopped, !processRunning
        else { return false }
        return CockpitStopScope.session(lead, includesWorkers: true).sessions(open: [], links: links)
            .contains(worker)
    }

    /// Whether the lead still gets this report from its linked worker: a link that has not reported, or
    /// one whose stop's end report reached the lead and then gave way to the reopened worker's own report
    /// on the receipt (TC#55). That report was recorded after the link was marked, and only once: its
    /// delivery marks the link again. Any other report of a reported link stays held, as before.
    static func reportStillOwed(
        _ report: DelegationReport, link: WorkerLink, receipt: ExternalDelegationReceipt?,
    ) -> Bool {
        guard link.reported else { return true }
        guard link.outcome == .cancelled, let markedAt = link.reportedAt, let recorded = receipt?.report,
              !recorded.isStopEndReport, recorded.reportedAt > markedAt else { return false }
        return recorded.outcome == (report.outcome ?? .success).rawValue
            && recorded.summary == ExternalDelegationReceipt.redactedSummary(report.summary)
            && recorded.path == report.path
            && recorded.nextStep == report.nextStep.map(ExternalDelegationReceipt.redactedSummary)
    }

    /// A stop's end report whose receipt already holds the reopened worker's own report stands in for
    /// nothing any more: it is neither delivered nor marks the link, so the own report goes as the first.
    static func isSuperseded(_ report: DelegationReport, receipt: ExternalDelegationReceipt?) -> Bool {
        ExternalDelegationReceipt.isStopEndReport(report) && receipt?.report.map { !$0.isStopEndReport } == true
    }

    /// Who ended the worker opens the report; the user ends one from a banner or card too.
    static let leadStopped = "Der Lead hat den Worker gestoppt"

    static func report(
        _ link: WorkerLink, work: OwnWork?, path: String?, cause: String = leadStopped,
    ) -> DelegationReport {
        report(delegationID: link.delegationID, branch: link.branch, work: work, path: path, cause: cause)
    }

    static func report(
        delegationID: String, branch: String?, work: OwnWork?, path: String?, cause: String,
    ) -> DelegationReport {
        let place = branch.map { "im Branch \($0)" } ?? "im Arbeitsordner"
        let state = if let work {
            // Counted as what only this branch holds: a commit another local branch has is not lost.
            (work.commits == 0 ? "Keine eigenen Commits \(place) (nichts, das nur dieser Branch hält)."
                : "\(work.commits) \(work.commits == 1 ? "eigener Commit" : "eigene Commits") "
                + "(Stand \(work.tip.prefix(10))) \(place).")
                + (work.uncommitted ? " Im Worktree liegen uncommittete Änderungen." : "")
        } else {
            "Eigene Commits \(place) waren nicht prüfbar."
        }
        return DelegationReport(
            delegationID: delegationID,
            summary: "\(cause), bevor er ein Ergebnis meldete. \(state) "
                + "Branch und Worktree bleiben unangetastet; die Dateiansprüche des Auftrags sind frei.",
            outcome: .cancelled, path: path,
            nextStep: "Stand prüfen; danach die Kachel schließen (close_tile) oder den Teil neu delegieren.",
        )
    }

    /// Nil when Git gave no full answer: nothing is assumed about work that could not be read. Counts
    /// like `GitWorktrees.removeIfUntouched`, which never removes a branch with such a commit.
    @MainActor static func ownWork(of link: WorkerLink, service: GitWorkspaceService) async -> OwnWork? {
        await ownWork(branch: link.branch, worktree: link.worktree, service: service)
    }

    @MainActor static func ownWork(branch: String?, worktree: String?, service: GitWorkspaceService) async -> OwnWork? {
        guard let branch, let worktree = worktree.map({ URL(fileURLWithPath: $0) }),
              case let .commit(tip) = await CockpitRemovedWorktrees.tip(
                  of: branch, repository: worktree, service: service,
              ),
              let unique = try? await service.text(worktree, [
                  "rev-list", "--count", "refs/heads/" + branch, "--not", "--exclude=" + branch, "--branches",
              ]), let commits = Int(unique),
              let status = try? await service.text(worktree, ["status", "--porcelain", "--untracked-files=all"])
        else { return nil }
        return OwnWork(commits: commits, tip: tip, uncommitted: !status.isEmpty)
    }
}

extension CockpitRootView {
    /// Under its own restart lock with no process: what a confirmed stop of this session leaves
    /// behind. A stopped project or an unreadable latch is no such proof.
    func restsStopped(_ session: WorkspaceSession, latch: CockpitScopeStopLatch = .shared) -> Bool {
        !latch.loadFailed && latch.state.sessions.contains(session.id)
            && runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true
    }

    /// Writes the stopped worker's end report once and notes it on the delegation's receipt, which
    /// frees its file claims (`WriterClaimRelease`). The report file takes the normal path to the lead,
    /// which marks the link. True when the report was written now.
    func settleStoppedWorker(
        _ worker: WorkspaceSession, stoppedBy lead: SessionID?, inbox: DelegationInbox = .standard,
        latch: CockpitScopeStopLatch = .shared, executor: any GitCommandExecuting = CockpitGitWorkspace.executor,
        cause: String = CockpitStoppedWorkerReceipt.leadStopped, receipt: ExternalDelegationReceipt? = nil,
    ) async -> Bool {
        guard CockpitWorkerLinks.shared.links[worker.id] != nil else {
            // No lead stopped a worker without one: the report does not claim it.
            let cause = cause == CockpitStoppedWorkerReceipt.leadStopped ? CockpitStoppedWorkerReceipt.workerStopped
                : cause
            return await settleUnlinkedStoppedWorker(
                worker, receipt: receipt, inbox: inbox, latch: latch, executor: executor, cause: cause,
            )
        }
        guard let link = CockpitWorkerLinks.shared.links[worker.id], CockpitStoppedWorkerReceipt.applies(
            to: worker.id, lead: lead, links: CockpitWorkerLinks.shared.links,
            scopeStopped: !latch.loadFailed && latch.state.sessions.contains(worker.id),
            processRunning: runtimeStore.runtime(for: worker.id)?.lifecycle.isRunning == true,
        ) else { return false }
        let work = await CockpitStoppedWorkerReceipt.ownWork(of: link, service: GitWorkspaceService(executor: executor))
        // Read after the last suspension and written at once: no other report can slip in between.
        guard CockpitWorkerLinks.shared.links[worker.id] == link, restsStopped(worker, latch: latch),
              !CockpitDelegationTerminalOutcome.hasOriginalReport(link.delegationID, in: inbox) else { return false }
        let report = CockpitStoppedWorkerReceipt.report(
            link, work: work, path: Self.place(of: link), cause: cause,
        )
        do { try inbox.submit(report) } catch {
            CockpitOrchestrationLog.logger.error(
                "delegation \(link.delegationID, privacy: .public) stop report not written; delegation stays open",
            )
            return false
        }
        inbox.recordSessionReport(report)
        CockpitOrchestrationLog.logger.notice(
            "delegation \(link.delegationID, privacy: .public) ended by its lead's stop: abort report written",
        )
        return true
    }

    /// A reported link reads its receipt: a stop's end report may have given way to the worker's own (TC#55).
    func reportStillOwed(_ report: DelegationReport, link: WorkerLink, in inbox: DelegationInbox) -> Bool {
        CockpitStoppedWorkerReceipt.reportStillOwed(
            report, link: link, receipt: link.reported ? inbox.sessionReceipt(id: report.delegationID) : nil,
        )
    }

    /// Whether a linked worker's report is claimed for its lead. A stop's end report the reopened worker's
    /// own report superseded is settled instead: nothing to deliver (TC#55).
    func owesClaim(_ pending: PendingDelegationReport, _ link: WorkerLink, _ inbox: DelegationInbox) -> Bool {
        guard !supersededStopReport(pending.report, in: inbox) else {
            acknowledgeOrLog(pending, in: inbox)
            return false
        }
        return reportStillOwed(pending.report, link: link, in: inbox)
    }

    /// Reads the receipt only for a stop's end report.
    func supersededStopReport(_ report: DelegationReport, in inbox: DelegationInbox) -> Bool {
        ExternalDelegationReceipt.isStopEndReport(report)
            && CockpitStoppedWorkerReceipt.isSuperseded(report, receipt: inbox.sessionReceipt(id: report.delegationID))
    }

    /// The completion a stopped worker leaves when its lead closes it before the report reached the
    /// link: the book entry `recordWorkerCompletion` writes only for a reported link. Nil without a report.
    func stoppedWorkerCompletion(
        _ worker: WorkspaceSession, inbox: DelegationInbox = .standard,
    ) async -> WorkerCompletionRecord? {
        guard let link = CockpitWorkerLinks.shared.links[worker.id], !link.reported else { return nil }
        let id = link.delegationID
        let receipt = await Task.detached(priority: .utility) { inbox.sessionReceipt(id: id) }.value
        return CockpitCompletionRecords.record(
            .init(session: worker, link: link, receipt: receipt), now: Date(), automatic: false,
            reason: CockpitStoppedWorkerReceipt.closeReason,
        )
    }
}
