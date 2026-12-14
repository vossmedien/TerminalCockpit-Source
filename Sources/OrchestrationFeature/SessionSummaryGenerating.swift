import CoreDomain
import Foundation

/// A separate, read-only model call. The caller supplies a captured history, never a live source turn.
public protocol SessionSummaryGenerating: Sendable {
    func generate(
        requestID: UUID, accountID: AccountID, prompt: String, model: OrchestrationModelSelection,
        claudeConfiguration: URL?, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment
    func cancel(requestID: UUID) async
}
