import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

extension CockpitStoppedWorkerReceipt {
    /// Who ended the worker is not known when the receipt pass finds it stopped.
    static let workerStopped = "Der Worker wurde gestoppt"

    static func endsStoppedDelegation(
        _ receipt: ExternalDelegationReceipt, hasReport: Bool, stopOrigin: CockpitStopOrigin?, restsStopped: Bool,
        processRunning: Bool, awaitsRelaunch: Bool,
    ) -> Bool {
        receipt.state == .started && receipt.report == nil && !hasReport && restsStopped && !processRunning
            && !awaitsRelaunch && stopOrigin == .control
    }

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
