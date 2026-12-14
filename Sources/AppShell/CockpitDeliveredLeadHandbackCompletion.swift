import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    /// The durable delivered receipt, rather than a historic complete Goal, admits one exact completion.
    func projectDeliveredLeadHandbackCompletion(
        _ receipt: LeadHandbackReceipt,
    ) async throws -> (worker: WorkspaceSession, marker: String, objective: String)? {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        guard let controller = orchestration,
              try deliveredLeadHandbackCompletionAllowed(controller, permit: permit),
              let goalCreatedAt = receipt.origin.goalCreatedAt,
              let objective = receipt.origin.objective
        else { return nil }

        let authority = try await requireLeadHandbackAuthority(receipt)
        guard try deliveredLeadHandbackCompletionAllowed(controller, permit: permit),
              authority.goal.state == .complete,
              let settled = try DelegationInbox.standard.leadHandback(digest: receipt.reportDigest),
              settled == receipt, settled.deliveryComplete,
              settled.acceptsPresentation(of: receipt.origin.identity, revision: receipt.sourceRevision),
              let origin = controller.currentContext(forSession: authority.worker.id)?.identity,
              OrchestrationCurrentSession.matches(origin, authority.worker)
        else { return nil }

        guard try deliveredLeadHandbackCompletionAllowed(controller, permit: permit),
              let completed = await controller.completeDeliveredLeadHandbackOrigin(
                  reportDigest: settled.reportDigest, sourceRevision: settled.sourceRevision,
                  origin: origin, lead: settled.lead.identity,
                  goalCreatedAt: goalCreatedAt, objective: objective,
              )
        else { return nil }

        guard try deliveredLeadHandbackCompletionAllowed(controller, permit: permit),
              let current = try? await requireLeadHandbackAuthority(settled),
              current.worker.id == authority.worker.id, current.goal.state == .complete,
              current.goal.native?.createdAt == goalCreatedAt, current.goal.objective == objective,
              let currentReceipt = try DelegationInbox.standard.leadHandback(digest: receipt.reportDigest),
              currentReceipt == settled, currentReceipt.deliveryComplete,
              completed.source.nativeGoalCreatedAt == goalCreatedAt, completed.source.goal == objective,
              let worker = workspaceSessions.first(where: { $0.id == current.worker.id }),
              CockpitSessionPresentationFacts.isCurrentCompletion(
                  completed, session: worker, nativeGoalCreatedAt: goalCreatedAt,
              ),
              let marker = CockpitCompletedSessionClosure.presentationMarker(for: completed, session: worker),
              try deliveredLeadHandbackCompletionAllowed(controller, permit: permit)
        else { return nil }
        return (worker, marker, objective)
    }

    private func deliveredLeadHandbackCompletionAllowed(
        _ controller: OrchestrationController, permit: CockpitGlobalStopPermit,
    ) throws -> Bool {
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        return orchestration === controller && controller.workAllowed() && !controller.isPaused
            && controller.state.settings.enabled && controller.state.settings.mode == .steer
    }
}
