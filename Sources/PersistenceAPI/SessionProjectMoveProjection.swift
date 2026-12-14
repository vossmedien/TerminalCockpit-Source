import CoreDomain
import Foundation

public extension PersistedSessionReference {
    /// Pure projection: a move cannot change native identity, history ownership or configuration.
    func applyingProjectMove(_ request: SessionProjectMoveRequest, at date: Date = Date()) throws -> Self {
        try request.validate()
        let source = request.source
        guard id == source.sessionID, projectID == source.projectID,
              accountID == source.runtime.accountID, effectiveHistoryAccountID == source.historyAccountID,
              threadID == source.threadID, workingDirectory == source.workingDirectory,
              model == source.runtime.model, reasoning == source.runtime.reasoningEffort,
              permissions == source.permissions,
              memory == source.memory else { throw SessionProjectMoveError.sourceChanged }
        return .init(
            id: id, projectID: request.destination.projectID, accountID: accountID,
            historyAccountID: historyAccountID, threadID: threadID, name: name,
            model: model, reasoning: reasoning, permissions: permissions, memory: memory,
            computerUsePolicy: computerUsePolicy, workingDirectory: request.destination.workingDirectory,
            updatedAt: date, handoffOrigin: handoffOrigin,
        )
    }
}
