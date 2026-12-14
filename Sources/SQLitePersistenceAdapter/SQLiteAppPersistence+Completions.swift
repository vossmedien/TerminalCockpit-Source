import CoreDomain
import Foundation
import PersistenceAPI

extension SQLiteAppPersistence: WorkerCompletionPersistence {
    public func saveCompletion(_ record: WorkerCompletionRecord) throws {
        try CompletionStore(connection: connection).save(record)
    }

    public func completion(id: String) throws -> WorkerCompletionRecord? {
        try CompletionStore(connection: connection).record(id: id)
    }

    public func removeCompletion(id: String) throws {
        try CompletionStore(connection: connection).remove(id: id)
    }

    public func completions(_ query: WorkerCompletionQuery) throws -> WorkerCompletionPage {
        try CompletionStore(connection: connection).page(query)
    }

    public func completionProjects() throws -> [WorkerCompletionProject] {
        try CompletionStore(connection: connection).projects()
    }

    public func completionSummary(_ query: WorkerCompletionQuery) throws -> WorkerCompletionSummary {
        try CompletionStore(connection: connection).summary(query)
    }
}

extension SQLiteAppPersistence: OrchestrationTaskHistoryPersistence {
    public func parkTasks(_ tasks: [OrchestrationTask], at date: Date) throws {
        guard !tasks.isEmpty else { return }
        try backUpOrchestrationDocument()
        try TaskHistoryStore(connection: connection).park(tasks, at: date)
    }

    public func parkedTasks(sessions: Set<SessionID>) throws -> [OrchestrationTask] {
        try TaskHistoryStore(connection: connection).tasks(sessions: sessions)
    }

    public func parkedTasks(ids: Set<OrchestrationTaskID>?, projectID: ProjectID?) throws -> [OrchestrationTask] {
        try TaskHistoryStore(connection: connection).tasks(ids: ids, projectID: projectID)
    }

    public func removeParkedTasks(_ ids: Set<OrchestrationTaskID>) throws {
        try TaskHistoryStore(connection: connection).remove(ids)
    }

    public func parkedSessionIDs() throws -> Set<SessionID> {
        try TaskHistoryStore(connection: connection).sessionIDs()
    }

    /// The stored document before tasks leave it: the first copy is kept for good, the latest is
    /// replaced each time. Ceiling: two files of the document's size (≤ 8 MiB each) beside the database.
    func backUpOrchestrationDocument() throws {
        let statement = try connection.prepare("SELECT payload FROM orchestration_state WHERE singleton_id = 1")
        guard try statement.next(), let payload = statement.text(at: 0) else { return }
        let directory = databaseURL.deletingLastPathComponent().appending(path: "Backups", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let first = directory.appending(path: "orchestration-before-task-history-first.json")
        if !FileManager.default.fileExists(atPath: first.path) {
            try Self.writePrivately(Data(payload.utf8), to: first)
        }
        let latest = directory.appending(path: "orchestration-before-task-history-latest.json")
        try Self.writePrivately(Data(payload.utf8), to: latest)
    }

    private static func writePrivately(_ data: Data, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw SQLitePersistenceError.operationFailed("backup \(url.lastPathComponent)") }
    }
}
