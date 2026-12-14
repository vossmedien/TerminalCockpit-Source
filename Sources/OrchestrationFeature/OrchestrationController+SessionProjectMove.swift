import CoreDomain
import Foundation
import PersistenceAPI

public extension OrchestrationController {
    func persistedProjectMoveSession(_ id: SessionID) async throws -> PersistedSessionReference? {
        guard let store = persistence as? any AppPersistence else { throw SessionProjectMoveError.persistenceFailed }
        return try await store.loadWorkspace().sessions.first { $0.id == id }
    }

    func projectMoveSourceIsUnchanged(_ expected: PersistedSessionReference) async throws -> Bool {
        guard let store = persistence as? any AppPersistence else { return false }
        return try await store.loadWorkspace().sessions.first(where: { $0.id == expected.id }) == expected
    }

    func prepareSessionProjectMove(
        _ request: SessionProjectMoveRequest, expectedSource: PersistedSessionReference,
    ) async throws {
        try requireSessionProjectMoveIdle(request)
        guard let store = persistence as? any AppPersistence else { throw SessionProjectMoveError.persistenceFailed }
        let workspace = try await store.loadWorkspace()
        guard workspace.sessions.first(where: { $0.id == expectedSource.id }) == expectedSource else {
            throw SessionProjectMoveError.sourceChanged
        }
        guard workspace.projects.contains(where: {
            $0.id == request.destination.projectID && $0.kind == .project
                && $0.canonicalPath == request.destination.projectPath
        }) else { throw SessionProjectMoveError.destinationChanged }
        try requireSessionProjectMoveIdle(request)
    }

    func requireSessionProjectMoveIdle(_ request: SessionProjectMoveRequest) throws {
        guard !delivering.contains(where: { $0.sessionID == request.source.sessionID }),
              !isEvaluating, !isAnsweringChat else { throw SessionProjectMoveError.busy }
        _ = try SessionProjectMoveOrchestration.applying(request, to: state)
    }

    /// The SQLite adapter commits the workspace binding and task projection in one transaction.
    /// Existing sessions/tasks/Goals are never recreated and no work is enqueued by this action.
    func commitSessionProjectMove(
        _ request: SessionProjectMoveRequest, expectedSource: PersistedSessionReference,
        authorize: @Sendable () throws -> Void,
    ) async throws -> PersistedSessionReference {
        try authorize()
        try requireSessionProjectMoveIdle(request)
        if let saveTask {
            _ = try await saveTask.value
        }
        try authorize()
        try requireSessionProjectMoveIdle(request)
        guard let store = persistence as? any SessionProjectMovePersistence else {
            throw SessionProjectMoveError.persistenceFailed
        }
        let expectedRevision = state.revision
        let projected = try SessionProjectMoveOrchestration.applying(request, to: state)
        let committed = try await store.commitSessionProjectMove(
            request, expectedSource: expectedSource, expectedOrchestrationRevision: expectedRevision,
            orchestration: projected, authorize: authorize,
        )
        guard state.revision == expectedRevision else { throw SessionProjectMoveError.persistenceFailed }
        state = committed.orchestration
        generation += 1
        saveTask = Task { committed.orchestration.revision }
        contexts = contexts.filter { $0.key.sessionID != request.source.sessionID }
        liveSnapshots[request.source.sessionID] = nil
        let taskIDs = Set(state.tasks.filter { $0.responsibleSession?.sessionID == request.source.sessionID }.map(\.id))
        pending.removeAll { taskIDs.contains($0) }
        for id in taskIDs {
            snapshots[id] = nil
        }
        return committed.session
    }
}
