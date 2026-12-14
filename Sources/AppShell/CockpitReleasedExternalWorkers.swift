import CockpitInboxFeature
import CoreDomain
import Foundation

extension CockpitRootView {
    /// An external agent's worker has no link and no recorded acceptance: a cancelled, failed or timed-out
    /// report releases it; a successful one closes through its integration (`closeFinishedExternalWorkers`).
    func stopReleasedExternalWorkers(now _: Date) async -> Int {
        // A held tile stays a candidate until its receipt shows a released report: only then is the hold logged.
        let candidates = workspaceSessions.compactMap { session -> (WorkspaceSession, String, String?)? in
            guard CockpitWorkerLinks.shared.links[session.id] == nil,
                  runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
                  // The started link names any delegation; the folder only an 8-digit one (not a board intake).
                  let id = CockpitWorkerLinks.shared.externalLinks[session.id]?.delegationID
                  ?? CockpitRemovedWorktrees.delegationID(ofWorktree: session.path) else { return nil }
            return (session, id, releasedWorkerHold(session, link: nil))
        }
        guard !candidates.isEmpty else { return 0 }
        let ids = Set(candidates.map(\.1))
        let receipts = await Task.detached(priority: .utility) {
            ids.reduce(into: [String: ExternalDelegationReceipt]()) {
                $0[$1] = DelegationInbox.standard.agentReceipt(id: $1)
            }
        }.value
        var stopped = 0
        for (session, id, hold) in candidates where stopped < CockpitReleasedWorkers.batchLimit {
            guard let receipt = receipts[id],
                  CockpitRemovedWorktrees.isReportedExternalWorker(session, receipt: receipt),
                  let report = receipt.report, let outcome = DelegationOutcome(reported: report.outcome),
                  outcome != .success else { continue }
            // TC#113: the cancelled board intake 7215D2CA kept its CLI on Inhouse without any logged reason.
            if let hold {
                CockpitReleasedWorkers.noteHold(session.id, delegation: id, outcome: outcome.rawValue, reason: hold)
                continue
            }
            let stillDue: @MainActor () -> Bool = {
                CockpitWorkerLinks.shared.links[session.id] == nil
                    && Date().timeIntervalSince(max(
                        report.reportedAt,
                        releasedWorkerUserInput(session.id) ?? .distantPast,
                    ))
                    >= CockpitReleasedWorkers.grace
            }
            guard stillDue() else { continue }
            if await stopIdleProcess(session, reason: "released external worker \(id)", stillDue: stillDue) {
                stopped += 1
            }
        }
        return stopped
    }
}
