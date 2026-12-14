import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// A worker the session asked for is approved without the user in YOLO mode, unless it touches
    /// protected ground: production, deploys, infrastructure, main, irreversible git work or
    /// publishing, and for a chat's helper any publishing wording.
    func approvesDelegationAutomatically(_ pending: PendingDelegation, reason: String?) -> Bool {
        guard let settings = orchestration?.state.settings, settings.confirmsYesNoAutomatically else { return false }
        let text = [
            pending.task, reason ?? "", pending.action.task ?? "", pending.action.goal ?? "",
            pending.action.contract.map { WorkerBrief.contractSection($0, task: pending.task) } ?? "",
        ].joined(separator: "\n")
        return !settings.yoloKeepsSensitiveQuestions
            || !OrchestrationProtectedGround.concerns(text, publishingStrictly: isChatSession(pending.requester))
    }

    /// A newer request of the same session replaces its unanswered one: that card goes.
    func withdrawSupersededDelegations(of requester: SessionID, except id: String) {
        for old in CockpitWorkerLinks.shared.approvals where old.requester == requester && old.id != id {
            _ = CockpitWorkerLinks.shared.takeApproval(old.id)
            CockpitOrchestrationLog.logger.notice(
                "delegation \(old.id, privacy: .public) superseded by \(id, privacy: .public)",
            )
        }
    }
}
