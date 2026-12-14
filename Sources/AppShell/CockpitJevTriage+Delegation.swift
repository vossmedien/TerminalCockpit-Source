import CoreDomain
import OrchestrationFeature

extension CockpitJevTriage: OrchestrationDelegationRecommending {
    func delegationSuggestions(
        for snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) -> [OrchestrationTaskID: DecisionDelegationRecommendation] {
        snapshots.reduce(into: [:]) { result, entry in
            result[entry.key] = delegationSuggestion(for: entry.key, revision: entry.value.revision)
        }
    }
}
