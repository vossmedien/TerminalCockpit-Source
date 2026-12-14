import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    func planManagedDelegation(
        _ request: DelegationRequest, requester: WorkspaceSession, title: String,
    ) async throws -> OrchestrationSessionRequestResult {
        guard let controller = orchestration, controller.state.settings.enabled, !controller.isPaused else {
            throw OrchestrationError.unavailable
        }
        guard request.provider == nil, request.account == nil else {
            return await controller.planDelegation(
                sessionID: requester.id, sessionTitle: title, task: request.task, provider: request.provider,
                reason: request.reason, contract: request.contract,
                busyWait: CockpitDelegationDeferrals.busyWait, turnLimit: CockpitDelegationDeferrals.turnLimit,
            )
        }
        guard let project = projectController.projects.first(where: { $0.id == requester.projectID }) else {
            throw NewSessionTaskRequest.Failure.wrongProject
        }
        let permit = try CockpitScopeStopLatch.shared.requireWorkAllowed(
            session: requester.id, project: project.id,
        )
        let offered = await newSessionTaskCandidates(projectID: project.id, parent: requester)
        let selection = try NewSessionTaskRequest(
            projectID: project.id, projectName: project.name, projectPath: project.canonicalPath, provider: nil,
            task: Self.externalRoutingTask(request, origin: "Delegierter Auftrag einer verwalteten Eltern-Session."),
            candidates: offered.candidates, unavailable: offered.unavailable,
        )
        let result = try await controller.planAutomaticDelegation(
            selection, sessionID: requester.id, sessionTitle: title,
            busyWait: CockpitDelegationDeferrals.busyWait, turnLimit: CockpitDelegationDeferrals.turnLimit,
            authorize: managedDelegationAuthorization(requester, projectPath: project.canonicalPath, permit: permit),
        )
        if let action = Self.plannedDelegationAction(result) {
            try await selection.requireStillOffered(
                action, in: newSessionTaskCandidates(projectID: project.id, parent: requester).candidates,
            )
        }
        return result
    }

    private func managedDelegationAuthorization(
        _ parent: WorkspaceSession, projectPath: String, permit: CockpitGlobalStopPermit,
    ) -> @Sendable () async throws -> Void {
        {
            try await MainActor.run {
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                try CockpitScopeStopLatch.shared.requireAllowed(session: parent.id, project: parent.projectID)
                guard projectController.projects.contains(where: {
                    $0.id == parent.projectID && $0.canonicalPath == projectPath
                }), workspaceSessions.contains(where: {
                    $0.id == parent.id && $0.threadID == parent.threadID && $0.accountID == parent.accountID
                        && $0.effectiveHistoryAccountID == parent.effectiveHistoryAccountID
                        && $0.projectID == parent.projectID && $0.path == parent.path
                }) else { throw NewSessionTaskRequest.Failure.wrongProject }
            }
        }
    }

    static func plannedDelegationAction(_ result: OrchestrationSessionRequestResult) -> OrchestratorAction? {
        guard !result.failed else { return nil }
        return result.actions.first { $0.kind == .startSession }
    }

    func approveManagedDelegationIfAllowed(_ pending: PendingDelegation, reason: String?) async {
        guard approvesDelegationAutomatically(pending, reason: reason) else { return }
        CockpitOrchestrationLog.logger.notice("delegation \(pending.id, privacy: .public) approved by YOLO")
        // Take the approval before the chat note awaits: while it stayed listed, the question loop
        // rang a phone/Mac notification for an already approved delegation (build 1614, 00:05:21).
        answerDelegation(pending.id, text: "ja")
        await orchestration?.noteInChat(String(
            localized: "**Automatisch freigegeben (YOLO)** · \(pending.requesterTitle): \(pending.task)", bundle: .main,
        ))
    }
}
