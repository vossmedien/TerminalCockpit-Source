import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    func failOverBoundSession(_ current: WorkspaceSession, using policy: CockpitAccountExhaustionFallbackPolicy) async {
        guard let reference = modelSwitchReference(for: current) else { return }
        CockpitAccountExhaustionFallbackReceipts.begin(
            current.id, source: current, policy: policy,
            sourceGoalStatus: orchestration?.nativeGoalStatuses[current.id],
        )
        let request = PendingSessionHandoff(
            current: current, reference: reference,
            targetAccounts: [], sourceIsActive: reference.status.isActivelyRunning,
        )
        let preserveModel = policy.preservesModel == true && targetSupportsCurrentModel(reference, policy: policy)
        do {
            _ = try await performThreadTransfer(
                request, targetAccountID: policy.targetAccountID,
                modelSelection: preserveModel ? nil : policy.selection,
                allowsNativeGoalRecreation: false,
                restoreAfterTransfer: workspaceTiles.isVisible(current.id)
                    || runtimeStore.runtime(for: current.id)?.lifecycle.isRunning == true,
            )
            CockpitAccountExhaustionFallbackReceipts.complete(current.id)
        } catch {
            CockpitAccountExhaustionFallbackReceipts.failed(current.id, error: error)
            orchestration?.reportConnectionError(error)
        }
    }

    private func targetSupportsCurrentModel(
        _ reference: ProjectSessionReference, policy: CockpitAccountExhaustionFallbackPolicy,
    ) -> Bool {
        guard let model = reference.model else { return true }
        guard case let .available(catalog) = modelCatalogController.state(for: policy.targetAccountID)
        else { return false }
        return catalog.visibleModels.contains { option in
            option.model == model && (reference.reasoning.map { effort in
                option.reasoningOptions.contains { $0.effort == effort }
            } ?? true)
        }
    }
}
