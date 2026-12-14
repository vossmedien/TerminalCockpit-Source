import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// TC#125 T3: a stop ends the delegation with exactly one abort report, also for a worker without a lead's
/// link (projectx e6b685fd, 18.11.2026: an external Codex worker stopped at 13:09:44 stayed `started`, only
/// its owner was reminded). Such a worker ends through its delegation receipt instead.
extension CockpitStoppedWorkerReceipt {
    /// Who ended the worker is not known when the receipt pass finds it stopped.
    static let workerStopped = "Der Worker wurde gestoppt"

    /// A started delegation without report whose worker rests under its own confirmed session stop
    /// (`cockpit_session_stop`). A running process, a relaunch still to come, the user's own stop (a worker
    /// to continue later; the banner's stop settles at once), an inactivity, project or global stop and an
    /// unknown origin end nothing here (TC#117).
    static func endsStoppedDelegation(
        _ receipt: ExternalDelegationReceipt, hasReport: Bool, stopOrigin: CockpitStopOrigin?, restsStopped: Bool,
        processRunning: Bool, awaitsRelaunch: Bool,
    ) -> Bool {
        receipt.state == .started && receipt.report == nil && !hasReport && restsStopped && !processRunning
            && !awaitsRelaunch && stopOrigin == .control
    }

    /// Writes the one abort report of a delegation from its receipt and marks it `ended`; the report file
    /// takes the normal path to the receipt's one acceptor (TC#64), which records it. False when the receipt
    /// is no longer `started`, a report exists (original, pending or this one) or the write failed.
    static func endFromReceipt(_ report: DelegationReport, in inbox: DelegationInbox, now: Date = Date()) -> Bool {
        let id = report.delegationID
        guard var receipt = inbox.externalReceipt(id: id), receipt.state == .started,
              !CockpitDelegationTerminalOutcome.hasOriginalReport(id, in: inbox) else { return false }
        do { try inbox.submit(report) } catch { return false }
        receipt.state = .ended
        receipt.reason = ExternalDelegationReceipt.redactedSummary(report.summary)
        receipt.attention = nil
        receipt.updatedAt = now
        _ = try? inbox.save(receipt)
        return true
    }
}

extension CockpitRootView {
    /// A worker without a lead's link: its started delegation receipt ends with the one abort report, on the
    /// same terms as a linked one (TC#125). Its branch comes from its external link, else its launch plan.
    func settleUnlinkedStoppedWorker(
        _ worker: WorkspaceSession, receipt given: ExternalDelegationReceipt?, inbox: DelegationInbox,
        latch: CockpitScopeStopLatch, executor: any GitCommandExecuting, cause: String,
    ) async -> Bool {
        guard restsStopped(worker, latch: latch) else { return false }
        let tile = worker.id.rawValue.uuidString.lowercased()
        let found = await Task.detached(priority: .utility) {
            given ?? inbox.recentReceipts(limit: .max)
                .first { $0.state == .started && $0.sessionID?.lowercased() == tile }
        }.value
        guard let receipt = found, receipt.state == .started, receipt.report == nil else { return false }
        let id = receipt.id
        let external = CockpitWorkerLinks.shared.externalLink(of: worker.id, delegation: id)
        let plan = NativeInstructionJournal.shared.records["worker-handoff:" + id]?.receipt.launchPlan
        let branch = external?.branch ?? plan?.branch
        let worktree = external?.worktree ?? (branch == nil ? nil : plan?.workingDirectory)
        let work = await CockpitStoppedWorkerReceipt.ownWork(
            branch: branch, worktree: worktree, service: GitWorkspaceService(executor: executor),
        )
        // Read after the last suspension: a restarted worker or a link bound meanwhile keeps its delegation.
        guard restsStopped(worker, latch: latch), CockpitWorkerLinks.shared.links[worker.id] == nil
        else { return false }
        let path = (worktree ?? plan?.workingDirectory).map { folder in
            branch.map { "\(folder) (Branch \($0))" } ?? folder
        }
        let report = CockpitStoppedWorkerReceipt.report(
            delegationID: id, branch: branch, work: work, path: path, cause: cause,
        )
        guard CockpitStoppedWorkerReceipt.endFromReceipt(report, in: inbox) else { return false }
        CockpitOrchestrationLog.logger.notice(
            "delegation \(id, privacy: .public) ended by a stop through its receipt: abort report written",
        )
        return true
    }
}
