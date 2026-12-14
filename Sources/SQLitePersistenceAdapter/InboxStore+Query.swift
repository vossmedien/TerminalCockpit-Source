import AutomationDomain
import Foundation
import InboxFeature

extension InboxStore {
    func page(_ query: InboxQuery) throws -> InboxPage {
        let (filter, values) = condition(query)
        let limit = min(200, max(1, query.limit)) + 1, offset = max(0, query.offset)
        let statement = try connection.prepare(pageSQL(query.sortOrder, filter: filter))
        // The filter's parameters repeat for every place it is used: outer query, then each candidate scan.
        let uses = query.sortOrder == .sourceUpdated ? 1 : 3
        var position: Int32 = 1
        for use in 0 ..< uses {
            try statement.bind(query.now.timeIntervalSince1970, at: position)
            position += 1
            for value in values {
                try statement.bind(value, at: position)
                position += 1
            }
            if use > 0 {
                try statement.bind(limit + offset, at: position)
                position += 1
            }
        }
        try statement.bind(limit, at: position)
        try statement.bind(offset, at: position + 1)
        var items = [InboxItem]()
        while try statement.next() {
            try items.append(decode(statement))
        }
        return InboxPage(items: Array(items.prefix(query.limit)), hasMore: items.count > query.limit)
    }

    func condition(_ query: InboxQuery) -> (String, [String]) {
        var clauses = [filter(query.filter)]
        var values = [String]()
        for (column, value) in [
            ("e.project_id", query.projectID?.rawValue.uuidString),
            ("e.session_id", query.sessionID?.rawValue.uuidString),
            ("e.schedule_id", query.scheduleID?.uuidString),
            ("e.kind", query.kind?.rawValue),
            ("e.question_id", query.questionID),
            ("e.status", query.status?.rawValue),
        ] {
            if let value {
                clauses.append("\(column) = ?"); values.append(value)
            }
        }
        let search = query.search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty {
            clauses.append("(instr(lower(e.title), lower(?)) > 0 OR instr(lower(e.body), lower(?)) > 0)")
            values.append(contentsOf: [String(search.prefix(500)), String(search.prefix(500))])
        }
        return (clauses.joined(separator: " AND "), values)
    }

    func pageSQL(_ order: InboxQuery.SortOrder, filter: String) -> String {
        let rows = "FROM cockpit_inbox_events e JOIN cockpit_inbox_dispositions d ON d.event_id = e.id"
        if order == .sourceUpdated {
            return "SELECT e.payload, d.payload \(rows) WHERE \(filter) ORDER BY e.updated_at DESC, e.id LIMIT ? OFFSET ?"
        }
        // Newest change of event or disposition first. Every row of the first `limit + offset` by
        // that maximum is among the first as many by event date or by disposition date (each with
        // the same id tie-break), so two indexed scans (migration 24) bound the rows whose payload is
        // parsed. Payload dates share JSONEncoder's reference epoch.
        let event = "json_extract(e.payload, '$.updatedAt')", disposition = "json_extract(d.payload, '$.updatedAt')"
        return """
        SELECT e.payload, d.payload \(rows)
        WHERE \(filter) AND e.id IN (
            SELECT id FROM (SELECT e.id AS id \(rows) WHERE \(filter) ORDER BY \(event) DESC, e.id LIMIT ?)
            UNION SELECT id FROM (SELECT e.id AS id \(rows) WHERE \(filter) ORDER BY \(disposition) DESC, e.id LIMIT ?)
        )
        ORDER BY max(\(event), \(disposition)) DESC, e.id LIMIT ? OFFSET ?
        """
    }

    /// Its status and kind terms equal the partial index `cockpit_inbox_inactivity` (migration 25).
    static let inactivitySQL = """
    SELECT e.payload, d.payload FROM cockpit_inbox_events e
    JOIN cockpit_inbox_dispositions d ON d.event_id = e.id
    WHERE e.updated_at < ? AND e.status IN ('waiting', 'working', 'unknown')
    AND (e.kind = 'decision' OR e.id LIKE 'work-package|%' OR e.id LIKE 'lead-handback|%')
    """

    /// Mirrors `InboxEvent.isOpen` and `InboxExpiry.tracksInactivity` on indexed columns; the caller
    /// still applies `InboxExpiry.expired` to each decoded entry.
    func inactivityCandidates(before: Date) throws -> [InboxItem] {
        let statement = try connection.prepare(Self.inactivitySQL)
        try statement.bind(before.timeIntervalSince1970, at: 1)
        var items = [InboxItem]()
        while try statement.next() {
            try items.append(decode(statement))
        }
        return items
    }

    private func filter(_ filter: InboxQuery.Filter) -> String {
        let visible = "d.visibility = 'normal' AND (d.snoozed_until IS NULL OR d.snoozed_until <= ?)"
        switch filter {
        case .decisions:
            // Mirrors `InboxEvent.attention == .decision`.
            return "\(visible) AND (e.status IN ('waiting', 'failed') "
                + "OR (e.kind = 'decision' AND e.status = 'working'))"
        case .attention: return "\(visible) AND e.status IN ('waiting', 'failed', 'unknown')"
        case .unread: return "\(visible) AND d.read_at IS NULL"
        case .all: return "? IS NOT NULL"
        case .ignored: return "? IS NOT NULL AND d.visibility = 'ignored'"
        case .archived: return "? IS NOT NULL AND d.visibility = 'archived'"
        case .snoozed: return "d.snoozed_until > ? AND d.visibility = 'normal'"
        case .resolved: return "? IS NOT NULL AND e.status IN ('resolved', 'superseded') AND d.visibility != 'archived'"
        }
    }

    func prune(before date: Date) throws {
        try connection.transaction {
            let predicate = """
            e.updated_at < ? AND e.status IN ('resolved', 'superseded', 'informational')
            AND d.visibility != 'ignored' AND (d.snoozed_until IS NULL OR d.snoozed_until <= ?)
            """
            let tombstones = try connection.prepare("""
            INSERT OR IGNORE INTO cockpit_inbox_tombstones
            SELECT e.id, e.revision FROM cockpit_inbox_events e JOIN cockpit_inbox_dispositions d ON d.event_id=e.id
            WHERE \(predicate)
            """)
            let delete = try connection.prepare("""
            DELETE FROM cockpit_inbox_events WHERE id IN (
              SELECT e.id FROM cockpit_inbox_events e JOIN cockpit_inbox_dispositions d ON d.event_id=e.id
              WHERE \(predicate))
            """)
            for statement in [tombstones, delete] {
                try statement.bind(date.timeIntervalSince1970, at: 1)
                try statement.bind(Date().timeIntervalSince1970, at: 2)
                try statement.run()
            }
        }
    }
}
