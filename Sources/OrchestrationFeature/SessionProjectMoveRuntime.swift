import CoreDomain
import Foundation

/// Read-only native preflight refused before any Goal, settings or writer mutation.
public struct SessionProjectMoveNotStarted: Error, Sendable {
    public let cause: String
    public init(cause: String) {
        self.cause = cause
    }
}

/// Emitted only after the native source directory, original Goal and unloaded writer were read back.
public struct SessionProjectMoveSourceRestored: Error, Sendable {
    public let proof: SessionProjectMoveProof
    public let cause: String

    public init(proof: SessionProjectMoveProof, cause: String) {
        self.proof = proof; self.cause = cause
    }
}

/// Uses the existing account/history/session backend; no thread or Goal is created by a move.
public protocol SessionProjectMoveRuntime: Sendable {
    func moveSessionProject(
        _ request: SessionProjectMoveRequest,
        backendConfiguration: Data?,
        previousProof: SessionProjectMoveProof?,
        expectedGoalCreatedAt: Int64?,
        requiresExistingGoal: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> SessionProjectMoveProof

    func restoreProjectMoveSource(
        _ request: SessionProjectMoveRequest, proof: SessionProjectMoveProof, backendConfiguration: Data?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> SessionProjectMoveProof
}
