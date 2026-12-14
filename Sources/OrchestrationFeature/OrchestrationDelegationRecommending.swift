import CoreDomain

/// Optional immutable advice. The existing delivery and native child observation own execution.
@MainActor
public protocol OrchestrationDelegationRecommending: OrchestrationSessionTriaging {
    func delegationSuggestions(
        for snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) -> [OrchestrationTaskID: DecisionDelegationRecommendation]
}
