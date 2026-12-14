import CoreDomain

/// Commits only the existing session's project projection and its exact orchestration revision.
/// The caller owns native proof, authorization, path validation and application writer locks.
public protocol SessionProjectMovePersistence: Sendable {
    func commitSessionProjectMove(
        _ request: SessionProjectMoveRequest, expectedSource: PersistedSessionReference,
        expectedOrchestrationRevision: Int, orchestration: OrchestrationState,
        authorize: @Sendable () throws -> Void,
    ) async throws -> SessionProjectMoveCommit
}

public struct SessionProjectMoveCommit: Equatable, Sendable {
    public let session: PersistedSessionReference
    public let orchestration: OrchestrationState

    public init(session: PersistedSessionReference, orchestration: OrchestrationState) {
        self.session = session; self.orchestration = orchestration
    }
}
