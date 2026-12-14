import CoreDomain
import OrchestrationFeature

public extension OrchestrationRuntimeRouter {
    func deliver(
        _ decision: OrchestrationDecision, expected: OrchestrationRuntimeSnapshot,
        model: OrchestrationModelSelection?,
        prepareTransport: @escaping @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        let isClaude = await claude.manages(decision.target)
        let isCLI = await cli.manages(decision.target)
        guard !isClaude else { throw OrchestrationError.unavailable }
        if isCLI {
            guard decision.actionKind == .userReply,
                  let original = codex as? any OrchestrationNativeUserDelivering else {
                throw OrchestrationError.unavailable
            }
            return try await original.deliverNativeUserInstruction(
                decision, expected: expected, model: model,
                prepareTransport: prepareTransport, authorize: authorize,
            )
        }
        return try await codex.deliver(
            decision, expected: expected, model: model,
            prepareTransport: prepareTransport, authorize: authorize,
        )
    }
}
