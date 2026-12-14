import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    /// Observes the existing configured backend. This port never creates or resumes one.
    func currentScheduleCoordinatorSource() async -> OrchestrationCoordinatorSourceBinding? {
        guard isPrimaryWindow, let orchestration, orchestration.state.settings.enabled,
              let accountID = orchestration.state.settings.orchestratorAccountID,
              let threadID = orchestration.state.settings.orchestratorThreadID else { return nil }
        let binding = await orchestration.existingCoordinatorSourceBinding(accountID: accountID, threadID: threadID)
        guard self.orchestration === orchestration, orchestration.state.settings.enabled,
              orchestration.state.settings.orchestratorAccountID == accountID,
              orchestration.state.settings.orchestratorThreadID == threadID else { return nil }
        return binding
    }

    func requireCurrentScheduleCoordinator(_ request: ScheduleControlRequest) async throws {
        guard case let .coordinator(expected, access) = request.caller else { return }
        guard orchestration?.currentSchedulingChatAccess() == access,
              await currentScheduleCoordinatorSource() == expected,
              orchestration?.currentSchedulingChatAccess() == access else { throw ScheduleControlError.denied }
    }

    /// The final synchronous storage fence also retains settings, published generation, STOP and reserve.
    func requireScheduleCoordinatorScope(
        _ binding: OrchestrationCoordinatorSourceBinding, access: OrchestrationSchedulingChatAccess, mutation: Bool,
    ) throws {
        guard orchestration?.state.settings.enabled == true,
              orchestration?.state.settings.orchestratorAccountID == binding.accountID,
              orchestration?.state.settings.orchestratorThreadID == binding.threadID,
              CockpitSessionInsight.publishedCoordinator == binding,
              orchestration?.currentSchedulingChatAccess() == access,
              CockpitSessionInsight.publishedCoordinatorAccess == access else { throw ScheduleControlError.denied }
        if mutation {
            guard orchestration?.state.settings.mode == .steer,
                  orchestration?.isPaused == false, orchestration?.workAllowed() == true else {
                throw ScheduleControlError.denied
            }
            _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            guard !CockpitStopScope.pauses(.orchestrator(projectID: nil), latch: .shared),
                  CockpitAccountWorkReserve.shared.blocked[binding.accountID] == nil else {
                throw ScheduleControlError.denied
            }
        }
    }
}
