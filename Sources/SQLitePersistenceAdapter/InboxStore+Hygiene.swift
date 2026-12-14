import AutomationDomain
import Foundation

extension InboxStore {
    /// Plans and applies `InboxHygiene` in one transaction, so no other write interleaves between the
    /// read and the archive. Only visible entries and completions (goal ends) are read; the first pass
    /// over a large history reads it once, later passes only the few visible entries.
    func applyHygiene(now: Date, context: InboxHygieneContext = .init()) throws -> InboxHygieneReport {
        var report = InboxHygieneReport()
        try connection.transaction {
            // Historical builds left dispositions behind when their event was pruned without FK
            // enforcement. The cleanup is idempotent and runs before every hygiene pass.
            try connection.execute("""
            DELETE FROM cockpit_inbox_dispositions
            WHERE NOT EXISTS (
                SELECT 1 FROM cockpit_inbox_events e WHERE e.id = cockpit_inbox_dispositions.event_id
            )
            """)
            let items = try hygieneCandidates()
            let plan = InboxHygiene.plan(items, now: now, context: context)
            guard !plan.isEmpty else { return }
            for item in items where plan.supersede.contains(item.id) && item.event.revision < Int.max {
                var event = item.event
                event.status = .superseded
                event.updatedAt = now
                event.revision += 1
                try writeEvent(event)
                report.superseded += 1
            }
            for item in items {
                guard let disposition = hygieneDisposition(item, plan: plan, now: now) else { continue }
                try writeDisposition(disposition)
                if disposition.visibility == .archived {
                    report.archived += 1
                } else {
                    report.grouped += 1
                }
            }
        }
        return report
    }

    private func hygieneDisposition(_ item: InboxItem, plan: InboxHygienePlan, now: Date) -> InboxDisposition? {
        let archive = plan.archive.contains(item.id)
        let count = plan.groupedCounts[item.id]
        guard archive || count != nil, item.disposition.revision < Int.max else { return nil }
        var next = item.disposition
        if archive {
            next.visibility = .archived
            next.snoozedUntil = nil
        }
        if let count {
            next.groupedCount = count
        }
        guard next != item.disposition else { return nil }
        next.updatedAt = now
        next.revision += 1
        return next
    }

    private func hygieneCandidates() throws -> [InboxItem] {
        let statement = try connection.prepare("""
        SELECT e.payload, d.payload FROM cockpit_inbox_events e
        JOIN cockpit_inbox_dispositions d ON d.event_id = e.id
        WHERE d.visibility = 'normal' OR e.id LIKE 'completion|%'
        """)
        var items = [InboxItem]()
        while try statement.next() {
            try items.append(decode(statement))
        }
        return items
    }
}
