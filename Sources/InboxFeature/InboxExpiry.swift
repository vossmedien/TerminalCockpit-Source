import AutomationDomain
import Foundation

/// Expiration changes only the notification, never the work package, delivery receipt or native goal.
public enum InboxExpiry {
    public static let inactivity: TimeInterval = 48 * 60 * 60

    public static func tracksInactivity(_ event: InboxEvent) -> Bool {
        event.kind == .decision || event.id.hasPrefix("work-package|") || event.id.hasPrefix("lead-handback|")
    }

    public static func expired(_ event: InboxEvent, at now: Date) -> InboxEvent? {
        guard event.isOpen, event.revision < Int.max,
              now.timeIntervalSince(event.updatedAt) > inactivity,
              tracksInactivity(event) else { return nil }
        var next = event
        next.status = .superseded
        next.body += "\n" + String(
            localized: "Verfallen: seit mehr als 48 Stunden ohne Bewegung. Der ursprüngliche Auftrag bleibt erhalten.",
            bundle: .main,
        )
        next.updatedAt = now
        next.revision += 1
        return next
    }
}

public extension InboxPersistence {
    /// Collect before writing; only candidates the store preselects are decoded (1694: every 60 s all
    /// 18 500 entries, 11 MB of JSON, were decoded to find about a dozen open decisions).
    func expireInactiveDecisions(now: Date) async throws {
        let candidates = try await inactivityCandidates(before: now.addingTimeInterval(-InboxExpiry.inactivity))
        let expired = candidates.compactMap { item in
            InboxExpiry.expired(item.event, at: now).map { ($0, item.event.revision) }
        }
        for (event, revision) in expired {
            try Task.checkCancellation()
            try await upsertInboxEvent(event, expectedRevision: revision)
        }
    }
}
