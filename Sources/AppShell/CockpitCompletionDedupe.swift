import AutomationDomain
import Foundation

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
