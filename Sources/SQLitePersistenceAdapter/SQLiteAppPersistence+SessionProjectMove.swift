import CoreDomain
import Foundation
import PersistenceAPI

extension SQLiteAppPersistence: SessionProjectMovePersistence {
    public func commitSessionProjectMove(
        _ request: SessionProjectMoveRequest, expectedSource: PersistedSessionReference,
        expectedOrchestrationRevision: Int, orchestration: OrchestrationState,
        authorize: @Sendable () throws -> Void = {},
    ) throws -> SessionProjectMoveCommit {
        try request.validate()
        try Task.checkCancellation()
        try authorize()
        return try connection.transaction {
            let workspace = try WorkspaceReader(connection: connection).load()
            guard let current = workspace.sessions.first(where: { $0.id == request.source.sessionID }),
                  current == expectedSource,
                  workspace.tiles.filter({ $0.sessionID == current.id })
                  .allSatisfy({ $0.projectID == current.projectID }) else {
                throw SessionProjectMoveError.sourceChanged
            }
            guard workspace.projects.contains(where: {
                $0.id == request.destination.projectID && $0.kind == .project
                    && $0.canonicalPath == request.destination.projectPath
            }) else { throw SessionProjectMoveError.destinationChanged }
            let saved = try OrchestrationStore(connection: connection).load()
            try validateProjectMoveOrchestration(
                orchestration, request: request, saved: saved, expectedRevision: expectedOrchestrationRevision,
            )
            let projected = try current.applyingProjectMove(request)
            try Task.checkCancellation()
            try authorize()
            try updateProjectMoveSession(projected)
            try saveProjectMoveOrchestration(orchestration, expectedRevision: expectedOrchestrationRevision)
            try Task.checkCancellation()
            try authorize()
            return SessionProjectMoveCommit(session: projected, orchestration: orchestration)
        }
    }
}

private extension SQLiteAppPersistence {
    func validateProjectMoveOrchestration(
        _ proposed: OrchestrationState, request: SessionProjectMoveRequest,
        saved: OrchestrationState, expectedRevision: Int,
    ) throws {
        guard expectedRevision >= 0, saved.revision == expectedRevision else {
            throw OrchestrationPersistenceError.revisionConflict(expected: saved.revision, actual: expectedRevision)
        }
        let (next, overflow) = expectedRevision.addingReportingOverflow(1)
        guard !overflow else { throw OrchestrationPersistenceError.revisionOverflow }
        guard proposed.revision == next else {
            throw OrchestrationPersistenceError.revisionConflict(expected: next, actual: proposed.revision)
        }
        let expected = try SessionProjectMoveOrchestration.applying(request, to: saved)
        guard proposed == expected, try proposed.bounded() == proposed else {
            throw OrchestrationPersistenceError.invalidPayload
        }
    }

    func updateProjectMoveSession(_ projected: PersistedSessionReference) throws {
        let session = try connection.prepare(
            "UPDATE session_references SET project_id = ?, working_directory = ?, updated_at = ? WHERE id = ?",
        )
        try session.bind(projected.projectID.rawValue.uuidString, at: 1)
        try session.bind(projected.workingDirectory, at: 2)
        try session.bind(projected.updatedAt.timeIntervalSince1970, at: 3)
        try session.bind(projected.id.rawValue.uuidString, at: 4)
        try session.run()
        let changed = try connection.prepare("SELECT changes()")
        guard try changed.next(), changed.integer(at: 0) == 1 else { throw SessionProjectMoveError.sourceChanged }
        let tiles = try connection.prepare(
            "UPDATE workspace_tiles SET project_id = ?, updated_at = ? WHERE session_id = ?",
        )
        try tiles.bind(projected.projectID.rawValue.uuidString, at: 1)
        try tiles.bind(projected.updatedAt.timeIntervalSince1970, at: 2)
        try tiles.bind(projected.id.rawValue.uuidString, at: 3)
        try tiles.run()
    }

    func saveProjectMoveOrchestration(_ state: OrchestrationState, expectedRevision: Int) throws {
        // OrchestrationStore.save opens its own transaction. This write joins the caller's transaction.
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        guard data.count <= OrchestrationStore.maximumPayloadBytes else {
            throw OrchestrationPersistenceError.payloadExceedsLimit(
                bytes: data.count, limit: OrchestrationStore.maximumPayloadBytes,
            )
        }
        guard let payload = String(data: data, encoding: .utf8) else {
            throw OrchestrationPersistenceError.invalidPayload
        }
        let statement = try connection.prepare("""
        INSERT INTO orchestration_state (singleton_id, revision, payload, updated_at) VALUES (1, ?, ?, ?)
        ON CONFLICT(singleton_id) DO UPDATE SET revision = excluded.revision,
            payload = excluded.payload, updated_at = excluded.updated_at WHERE orchestration_state.revision = ?
        """)
        try statement.bind(state.revision, at: 1)
        try statement.bind(payload, at: 2)
        try statement.bind(Date().timeIntervalSince1970, at: 3)
        try statement.bind(expectedRevision, at: 4)
        try statement.run()
        let changed = try connection.prepare("SELECT changes()")
        guard try changed.next(), changed.integer(at: 0) == 1 else {
            throw OrchestrationPersistenceError.revisionConflict(expected: expectedRevision + 1, actual: state.revision)
        }
    }
}
