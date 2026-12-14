import AutomationDomain
import Foundation

struct ScheduleStore {
    let connection: SQLiteConnection

    func action(id: UUID) throws -> ScheduledAction? {
        let statement = try connection.prepare("SELECT payload FROM cockpit_schedules WHERE id = ?")
        try statement.bind(id.uuidString, at: 1)
        guard try statement.next() else { return nil }
        return try AutomationPayload.decode(ScheduledAction.self, statement.text(at: 0))
    }

    func actions(includeArchived: Bool, limit: Int, offset: Int) throws -> [ScheduledAction] {
        let statement = try connection.prepare("""
        SELECT payload FROM cockpit_schedules WHERE (? = 1 OR status != 'archived')
        ORDER BY next_run_at IS NULL, next_run_at, id LIMIT ? OFFSET ?
        """)
        try statement.bind(includeArchived ? 1 : 0, at: 1)
        try statement.bind(min(200, max(1, limit)), at: 2)
        try statement.bind(max(0, offset), at: 3)
        return try readActions(statement)
    }

    func due(at date: Date, limit: Int) throws -> [ScheduledAction] {
        let statement = try connection.prepare("""
        SELECT payload FROM cockpit_schedules WHERE status='active' AND next_run_at <= ?
        ORDER BY next_run_at, id LIMIT ?
        """)
        try statement.bind(date.timeIntervalSince1970, at: 1)
        try statement.bind(min(200, max(1, limit)), at: 2)
        return try readActions(statement)
    }

    private func readActions(_ statement: SQLiteStatement) throws -> [ScheduledAction] {
        var actions = [ScheduledAction]()
        while try statement.next() {
            try actions.append(AutomationPayload.decode(
                ScheduledAction.self,
                statement.text(at: 0),
            ))
        }
        return actions
    }

    func save(
        _ action: ScheduledAction, expectedRevision: Int?,
        authorize: (@Sendable () throws -> Void)? = nil,
    ) throws {
        try action.validate()
        try connection.transaction {
            let old = try self.action(id: action.id)
            try AutomationPayload.checkRevision(
                actual: old?.revision,
                expected: expectedRevision,
                next: action.revision,
            )
            var saved = action
            // Claims advance this counter without changing the editable plan revision.
            saved.claimedRunCount = old?.claimedRunCount ?? action.claimedRunCount
            if saved.maximumRuns.map({ saved.claimedRunCount >= $0 }) == true {
                saved.nextRunAt = nil
            }
            try saved.validate()
            if let authorize {
                try Task.checkCancellation()
                try authorize()
            }
            try writeAction(saved)
        }
    }

    func writeAction(_ action: ScheduledAction) throws {
        let statement = try connection.prepare("""
        INSERT INTO cockpit_schedules VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET revision=excluded.revision, status=excluded.status,
        next_run_at=excluded.next_run_at, updated_at=excluded.updated_at, payload=excluded.payload
        """)
        try statement.bind(action.id.uuidString, at: 1)
        try statement.bind(action.revision, at: 2)
        try statement.bind(action.status.rawValue, at: 3)
        try statement.bind(action.nextRunAt?.timeIntervalSince1970, at: 4)
        try statement.bind(action.updatedAt.timeIntervalSince1970, at: 5)
        try statement.bind(AutomationPayload.encode(action), at: 6)
        try statement.run()
    }

    func acquireLease(ownerID: UUID, now: Date, until: Date) throws -> Bool {
        guard until > now, now.timeIntervalSince1970.isFinite, until.timeIntervalSince1970.isFinite else {
            throw AutomationStoreError.invalidInput("Ungültige Scheduler-Lease.")
        }
        return try connection.transaction {
            let statement = try connection
                .prepare("SELECT owner, expires_at FROM cockpit_scheduler_lease WHERE singleton=1")
            if try statement.next(), statement.text(at: 0) != ownerID.uuidString,
               let expiry = statement.double(at: 1), expiry > now.timeIntervalSince1970 {
                return false
            }
            let write = try connection.prepare("""
            INSERT INTO cockpit_scheduler_lease VALUES (1, ?, ?)
            ON CONFLICT(singleton) DO UPDATE SET owner=excluded.owner, expires_at=excluded.expires_at
            """)
            try write.bind(ownerID.uuidString, at: 1)
            try write.bind(until.timeIntervalSince1970, at: 2)
            try write.run()
            return true
        }
    }
}
