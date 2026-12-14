import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// A projection of already authorized moves, never a grant to mutate a session or its launch.
public struct SessionProjectMoveChain: Sendable {
    public let receipts: [SessionProjectMoveReceipt]
    public let current: SessionProjectMoveBinding
    public var origin: SessionProjectMoveBinding {
        receipts.first?.request.move.source ?? current
    }

    public var goalIdentitySHA256: String? {
        receipts.last?.proof?.goalIdentitySHA256
    }

    public init(current: SessionProjectMoveBinding, receipts: [SessionProjectMoveReceipt]) throws {
        let relevant = receipts.filter {
            $0.request.move.source.sessionID == current.sessionID && $0.request.move.source.threadID == current.threadID
        }
        for receipt in relevant {
            try receipt.validate()
            guard ![.moving, .unknown].contains(receipt.phase) else { throw SessionProjectMoveError.routingOwned }
        }
        let completed = relevant.filter { $0.phase == .moved }.sorted {
            ($0.completionOrdinal ?? 0) < ($1.completionOrdinal ?? 0)
        }
        guard Set(completed.compactMap(\.completionOrdinal)).count == completed.count else {
            throw SessionProjectMoveError.routingOwned
        }
        var previous: SessionProjectMoveReceipt?
        for receipt in completed {
            let source = receipt.request.move.source
            guard source.runtime.accountID == current.runtime.accountID,
                  source.historyAccountID == current.historyAccountID,
                  let proof = receipt.proof, proof.goalIdentitySHA256 != nil else {
                throw SessionProjectMoveError.routingOwned
            }
            if let previous, let prior = previous.proof {
                guard previous.request.move.targetBinding.hasSameNativeLocation(as: source),
                      proof.preservesGoalProgress(since: prior) else {
                    throw SessionProjectMoveError.routingOwned
                }
            }
            previous = receipt
        }
        guard completed.last.map({ $0.request.move.targetBinding.hasSameNativeLocation(as: current) }) ?? true else {
            throw SessionProjectMoveError.sourceChanged
        }
        self.current = current; self.receipts = completed
    }

    public func contains(_ binding: SessionProjectMoveBinding) -> Bool {
        binding == current || receipts
            .contains { $0.request.move.source == binding || $0.request.move.targetBinding == binding }
    }

    /// A launch can name an older location, while every current runtime/configuration field stays exact.
    public func binding(projectID: ProjectID, workingDirectory: String) throws -> SessionProjectMoveBinding {
        let candidates = [current] + receipts.map(\.request.move.source)
        guard candidates.contains(where: { $0.projectID == projectID && $0.workingDirectory == workingDirectory })
        else {
            throw SessionProjectMoveError.routingOwned
        }
        return .init(
            sessionID: current.sessionID,
            projectID: projectID,
            historyAccountID: current.historyAccountID,
            threadID: current.threadID,
            workingDirectory: workingDirectory,
            runtime: current.runtime,
            permissions: current.permissions,
            memory: current.memory,
        )
    }
}
