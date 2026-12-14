import CoreDomain
import PersistenceAPI
import SessionFeature

extension CockpitRootView {
    func changeNativeRuntimeSwitchModel(
        _ transaction: RuntimeSwitchTransaction, adapter: CockpitRuntimeSwitchAdapter,
        checkpoint: @escaping @MainActor (PersistedSessionReference) async throws -> Void,
    ) async throws {
        let source = adapter.source, target = transaction.intent.target
        guard let reference = modelSwitchReference(for: source), var persisted = source.persistedReference else {
            throw RuntimeJournalError.bindingChanged
        }
        persisted.model = target.model
        persisted.reasoning = target.reasoningEffort ?? source.reasoning
        try await checkpoint(persisted)
        try await performNativeModelChange(
            source, reference: reference,
            selection: .init(model: target.model, reasoningEffort: target.reasoningEffort ?? source.reasoning),
            policy: transaction.intent.turnPolicy, authorization: adapter.modelAuthorization, authorize: adapter.check,
        )
        adapter.nativeModelConfirmed = true
    }

    func confirmNativeRuntimeSwitchModel(
        _ transaction: RuntimeSwitchTransaction, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws -> Bool {
        guard adapter.nativeModelConfirmed, let target = transaction.target else { return false }
        let observed = try await runtimeHandoffGoal(runtimeSwitchSession(target, template: adapter.source))
        try adapter.authorize(transaction)
        switch (transaction.goal, observed) {
        case (nil, nil): return true
        case let (original?, current?):
            return original.nativeCreatedAt == current.nativeCreatedAt && original.objective == current.objective
                && original.tokenBudget == current.tokenBudget
        default: return false
        }
    }
}
