import AutomationDomain
import Foundation
import InboxFeature

struct InboxStore {
    let connection: SQLiteConnection

    func item(id: String) throws -> InboxItem? {
        let statement = try connection.prepare("""
        SELECT e.payload, d.payload FROM cockpit_inbox_events e
        JOIN cockpit_inbox_dispositions d ON d.event_id = e.id WHERE e.id = ?
        """)
        try statement.bind(id, at: 1)
        guard try statement.next() else { return nil }
        return try decode(statement)
    }

    func upsert(_ event: InboxEvent, expectedRevision: Int?) throws {
        guard !event.id.isEmpty, event.id.count <= 1000, event.title.count <= 500,
              event.body.count <= 32000, event.revision >= 0 else {
            throw AutomationStoreError.invalidInput("Ungültige Mitteilung.")
        }
        try connection.transaction {
            let old = try item(id: event.id)
            try AutomationPayload.checkRevision(
                actual: old?.event.revision,
                expected: expectedRevision,
                next: event.revision,
            )
            let tombstone = try connection.prepare("SELECT revision FROM cockpit_inbox_tombstones WHERE id = ?")
            try tombstone.bind(event.id, at: 1)
            guard try !(tombstone.next()) else { return }
            try writeEvent(event)
            if old == nil {
                try writeDisposition(InboxDisposition(eventID: event.id))
            }
        }
    }

    func writeEvent(_ event: InboxEvent) throws {
        let statement = try connection.prepare("""
        INSERT INTO cockpit_inbox_events VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET kind=excluded.kind, status=excluded.status,
        project_id=excluded.project_id, session_id=excluded.session_id, schedule_id=excluded.schedule_id,
        question_id=excluded.question_id,
        title=excluded.title, body=excluded.body, updated_at=excluded.updated_at,
        revision=excluded.revision, payload=excluded.payload
        """)
        let fields: [String?] = [
            event.id,
            event.kind.rawValue,
            event.status.rawValue,
            event.source.projectID?.rawValue.uuidString,
            event.source.sessionID?.rawValue.uuidString,
            event.source.scheduleID?.uuidString,
            event.source.questionID,
            event.title,
            event.body,
        ]
        for (index, field) in fields.enumerated() {
            try statement.bind(field, at: Int32(index + 1))
        }
        try statement.bind(event.updatedAt.timeIntervalSince1970, at: 10)
        try statement.bind(event.revision, at: 11)
        try statement.bind(AutomationPayload.encode(event), at: 12)
        try statement.run()
    }

    func save(_ disposition: InboxDisposition, expectedRevision: Int, expectedEventRevision: Int? = nil) throws {
        try connection.transaction {
            guard let old = try item(id: disposition.eventID) else { throw AutomationStoreError.notFound }
            if let expectedEventRevision, old.event.revision != expectedEventRevision {
                throw AutomationStoreError.revisionConflict(expected: expectedEventRevision, actual: old.event.revision)
            }
            try AutomationPayload.checkRevision(
                actual: old.disposition.revision,
                expected: expectedRevision,
                next: disposition.revision,
            )
            try writeDisposition(disposition)
        }
    }

    func writeDisposition(_ disposition: InboxDisposition) throws {
        let statement = try connection.prepare("""
        INSERT INTO cockpit_inbox_dispositions VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(event_id) DO UPDATE SET visibility=excluded.visibility, read_at=excluded.read_at,
        snoozed_until=excluded.snoozed_until, revision=excluded.revision, payload=excluded.payload
        """)
        try statement.bind(disposition.eventID, at: 1)
        try statement.bind(disposition.visibility.rawValue, at: 2)
        try statement.bind(disposition.readAt?.timeIntervalSince1970, at: 3)
        try statement.bind(disposition.snoozedUntil?.timeIntervalSince1970, at: 4)
        try statement.bind(disposition.revision, at: 5)
        try statement.bind(AutomationPayload.encode(disposition), at: 6)
        try statement.run()
    }

    func decode(_ statement: SQLiteStatement) throws -> InboxItem {
        try InboxItem(
            event: AutomationPayload.decode(InboxEvent.self, statement.text(at: 0)),
            disposition: AutomationPayload.decode(InboxDisposition.self, statement.text(at: 1)),
        )
    }
}
