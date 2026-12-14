import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitSessionProjectMoveControl {
    struct Projection {
        let generation: UInt64
        let evidence: SessionProjectMoveEvidence
    }

    static func requireEvidence() throws -> SessionProjectMoveEvidence {
        guard writes == 0, !unresolvedWrite, let projection, projection.generation == generation else {
            throw SessionProjectMoveError.routingOwned
        }
        return projection.evidence
    }

    static func loadProjection(
        in inbox: SessionProjectMoveInbox = .init(inbox: .standard),
        read: @Sendable (SessionProjectMoveInbox) async throws -> SessionProjectMoveEvidence = { inbox in
            try await Task.detached { try inbox.evidence() }.value
        },
    ) async throws {
        guard writes == 0, !unresolvedWrite else { throw SessionProjectMoveError.routingOwned }
        let captured = generation
        do {
            let evidence = try await read(inbox)
            guard captured == generation, writes == 0, !unresolvedWrite else {
                throw SessionProjectMoveError.routingOwned
            }
            projection = .init(generation: captured, evidence: evidence)
        } catch {
            projection = nil
            throw error
        }
    }

    /// Invalidate before every app-owned moving/terminal write, including failed/uncertain writes.
    static func transition(
        _ inbox: SessionProjectMoveInbox, id: String, expected: SessionProjectMovePhase,
        to phase: SessionProjectMovePhase, proof: SessionProjectMoveProof? = nil, detail: String? = nil,
        sourceLaunchReceiptID: UUID? = nil, sourceAssignmentSHA256: String? = nil,
        sourceHandoffIntentID: String? = nil,
    ) async throws -> SessionProjectMoveReceipt {
        guard generation < UInt64.max else { throw SessionProjectMoveError.routingOwned }
        generation += 1
        projection = nil
        writes += 1
        let result: SessionProjectMoveReceipt
        do {
            result = try await Task.detached {
                try inbox.transition(
                    id: id, expected: expected, to: phase, proof: proof, detail: detail,
                    sourceLaunchReceiptID: sourceLaunchReceiptID, sourceAssignmentSHA256: sourceAssignmentSHA256,
                    sourceHandoffIntentID: sourceHandoffIntentID,
                )
            }.value
        } catch {
            writes -= 1
            unresolvedWrite = true
            projection = nil
            throw error
        }
        writes -= 1
        try await loadProjection(in: inbox)
        return result
    }
}
