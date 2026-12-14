import AutomationDomain
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// Configure durable recovery before workspace restoration can pump the existing input queue.
    func configureAutomationInputs() async {
        guard isPrimaryWindow, let automation else { return }
        configureLiveAutomationInputs()
        await configureNativeInstructionPersistence(automation.nativeInstructions)
    }

    /// Rebind closures when another window becomes primary; persistence recovery is not repeated.
    func configureLiveAutomationInputs() {
        guard isPrimaryWindow else { return }
        configureNativeSessionNoteAuthorization()
        configureNativeInstructionAuthorization(namespace: ProjectLeadBinding.instructionScope) {
            projectLeadInstructionReadiness($0)
        }
        configureNativeInstructionAuthorization(namespace: ProjectLeadBinding.userInstructionScope) {
            projectLeadInstructionReadiness($0)
        }
        guard let automation else { return }
        automation.configureMailDelegation(prepareMailWorkRequest)
        automation.scheduleControl.authorization = scheduleControlAuthorization
        automation.scheduleControl.contextReader = scheduleControlSessionContext
        automation.scheduleControl.externalAudit = { await orchestration?.noteForUser($0) }
        automation.executor.configure(
            readiness: scheduledAgentReadiness, deliver: deliverScheduledAction, reconcile: reconcileScheduledAction,
        )
        automation.scheduleAuthorization.liveCheck = scheduledAgentNativeAuthorization
        automation.scheduleAuthorization.instructionLiveCheck = scheduledOrchestratorInstructionAuthorization
        configureNativeInstructionAuthorization { receipt in
            await automation.scheduleAuthorization.readiness(for: receipt)
        }
        configureNativeInstructionAuthorization(namespace: ScheduledOrchestratorInstruction.authorizationScope) {
            await automation.scheduleAuthorization.readiness(for: $0)
        }
        configureNativeInstructionAuthorization(namespace: WorkPackageInstruction.authorizationScope) {
            await workPackageNativeAuthorization($0)
        }
    }
}
