import CoreDomain
import Foundation
import PersistenceAPI

/// Orchestration tasks parked outside the orchestration document. Copying happens in one transaction
/// that reads every row back and compares it with the task it was given; a mismatch rolls it back.
struct TaskHistoryStore {
    let connection: SQLiteConnection

    func park(_ tasks: [OrchestrationTask], at date: Date) throws {
        try connection.transaction {
            for task in tasks {
                let insert = try connection.prepare(
                    "INSERT OR REPLACE INTO cockpit_task_history (task_id, session_id, project_id, parked_at, payload) "
                        + "VALUES (?, ?, ?, ?, ?)",
                )
                try insert.bind(task.id.rawValue.uuidString, at: 1)
                try insert.bind(task.owningSession?.sessionID.rawValue.uuidString, at: 2)
                try insert.bind(task.owningSession?.projectID.rawValue.uuidString, at: 3)
                try insert.bind(date.timeIntervalSince1970, at: 4)
                try insert.bind(CompletionStore.encode(task), at: 5)
                try insert.run()
            }
            let stored = try Dictionary(
                self.tasks(where: "task_id", in: tasks.map(\.id.rawValue.uuidString)).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first },
            )
            guard tasks.allSatisfy({ stored[$0.id] == $0 }) else {
                throw SQLitePersistenceError.corruptData("task history copy differs")
            }
        }
    }

    func tasks(sessions: Set<SessionID>) throws -> [OrchestrationTask] {
        try tasks(where: "session_id", in: sessions.map(\.rawValue.uuidString))
    }

    func tasks(ids: Set<OrchestrationTaskID>?, projectID: ProjectID?) throws -> [OrchestrationTask] {
        let candidates = if let ids {
            try tasks(where: "task_id", in: ids.map(\.rawValue.uuidString))
        } else if let projectID {
            try tasks(where: "project_id", in: [projectID.rawValue.uuidString])
        } else {
            try tasks(where: nil, in: [])
        }
        return candidates.filter { task in projectID.map { task.owningSession?.projectID == $0 } ?? true }
    }

    func remove(_ ids: Set<OrchestrationTaskID>) throws {
        try connection.transaction {
            for chunk in Self.chunks(ids.map(\.rawValue.uuidString)) {
                let filter = CompletionStore.membership("task_id", count: chunk.count)
                let statement = try connection.prepare("DELETE FROM cockpit_task_history WHERE " + filter)
                try CompletionStore(connection: connection).bind(chunk.map { .text($0) }, to: statement)
                try statement.run()
            }
        }
    }

    func sessionIDs() throws -> Set<SessionID> {
        let statement = try connection.prepare(
            "SELECT DISTINCT session_id FROM cockpit_task_history WHERE session_id IS NOT NULL",
        )
        var sessions = Set<SessionID>()
        while try statement.next() {
            if let raw = statement.text(at: 0), let id = UUID(uuidString: raw) {
                sessions.insert(SessionID(rawValue: id))
            }
        }
        return sessions
    }

    /// `column` nil reads every row.
    private func tasks(where column: String?, in keys: [String]) throws -> [OrchestrationTask] {
        let groups = column == nil ? [[]] : Self.chunks(keys)
        var tasks: [OrchestrationTask] = []
        for chunk in groups {
            let filter = column.map { " WHERE " + CompletionStore.membership($0, count: chunk.count) } ?? ""
            let statement = try connection.prepare("SELECT payload FROM cockpit_task_history" + filter)
            try CompletionStore(connection: connection).bind(chunk.map { .text($0) }, to: statement)
            while try statement.next() {
                guard let payload = statement.text(at: 0) else { continue }
                try tasks.append(JSONDecoder().decode(OrchestrationTask.self, from: Data(payload.utf8)))
            }
        }
        return tasks
    }

    /// SQLite's bound-parameter ceiling is far above this; chunks keep one statement small.
    private static func chunks(_ keys: [String]) -> [[String]] {
        stride(from: 0, to: keys.count, by: 500).map { Array(keys[$0 ..< min($0 + 500, keys.count)]) }
    }
}
