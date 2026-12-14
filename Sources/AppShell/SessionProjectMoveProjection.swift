import CoreDomain
import Foundation
import PersistenceAPI

extension WorkspaceSession {
    func movedProject(
        using request: SessionProjectMoveRequest, project: PersistedProject, at date: Date = Date(),
    ) throws -> WorkspaceSession {
        guard let reference = persistedReference else { throw SessionProjectMoveError.sourceChanged }
        _ = try reference.applyingProjectMove(request)
        guard project.id == request.destination.projectID, project.canonicalPath == request.destination.projectPath
        else { throw SessionProjectMoveError.destinationChanged }
        return .init(
            id: id, threadID: threadID, projectID: project.id, accountID: accountID,
            historyAccountID: historyAccountID, project: project.name, session: session,
            account: account, model: model, reasoning: reasoning, permissions: permissions,
            memory: memory, computerUsePolicy: computerUsePolicy,
            path: request.destination.workingDirectory, activity: activity,
            instructions: instructions, transcript: transcript, updatedAt: date,
            restoration: restoration, handoffOrigin: handoffOrigin,
        )
    }
}

extension WorkspaceTileCollection {
    /// Reconstruct through the existing persistence contract, preserving tile IDs/visibility/order.
    func movingProject(
        of request: SessionProjectMoveRequest, before: [WorkspaceSession], after: [WorkspaceSession],
        at date: Date = Date(),
    ) -> WorkspaceTileCollection {
        let tiles = persisted(using: before).map { tile in
            guard tile.sessionID == request.source.sessionID else { return tile }
            return PersistedWorkspaceTile(
                id: tile.id, projectID: request.destination.projectID, sessionID: tile.sessionID,
                visibility: tile.visibility, sortOrder: tile.sortOrder, updatedAt: date,
            )
        }
        return .init(workspace: .init(tiles: tiles), sessions: after)
    }
}
