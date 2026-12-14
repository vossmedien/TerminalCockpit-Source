import Foundation
import PersistenceAPI

public extension SQLiteAppPersistence {
    func registerProject(
        _ project: PersistedProject, authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> PersistedProject {
        try Task.checkCancellation()
        try authorize()
        return try connection.transaction {
            // Read inside the write transaction: another caller's sessions/layouts must survive.
            let workspace = try WorkspaceReader(connection: connection).load()
            if let existing = workspace.projects.first(where: { $0.canonicalPath == project.canonicalPath }) {
                return existing
            }
            var registered = project
            registered.sortOrder = (workspace.projects.map(\.sortOrder).max() ?? -1) + 1
            try Task.checkCancellation()
            try authorize()
            try WorkspaceWriter(connection: connection).insert(registered)
            return registered
        }
    }
}
