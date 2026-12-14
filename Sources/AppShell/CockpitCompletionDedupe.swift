import AutomationDomain
import Foundation

/// One finish of one session is one completion. A worker's report ("Ergebnis gemeldet") and its goal
/// ("Ziel erreicht"), or two observers of the same goal, each made their own entry: 84 of 108 sessions
/// finishing on 25.10.2026 showed twice in the Inbox, the coordinator chat and on the iPhone.
/// Ceiling: a session that finishes two different goals within `window` shows only the first, and the
/// Inbox hygiene measures "finished" from that first entry (a question asked between both stays open).
enum CockpitCompletionDedupe {
    static let window: TimeInterval = 30 * 60

    static func repeats(_ event: InboxEvent, among known: [InboxEvent]) -> Bool {
        guard let session = event.source.sessionID else { return false }
        return known.contains { other in
            other.id != event.id && other.id.hasPrefix("completion|") && other.source.sessionID == session
                && other.source.threadID == event.source.threadID
                && abs(event.createdAt.timeIntervalSince(other.createdAt)) < window
        }
    }
}
