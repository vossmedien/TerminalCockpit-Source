import CoreDomain
import Foundation

/// Sends an explicit user turn through a lease on the original native backend. Implementations
/// must fail closed when that exact backend is unavailable; they never create a replacement.
public protocol OrchestrationNativeUserDelivering: Sendable {
    func deliverNativeUserInstruction(
        _ decision: OrchestrationDecision,
        expected: OrchestrationRuntimeSnapshot,
        model: OrchestrationModelSelection?,
        prepareTransport: @escaping @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt
}
