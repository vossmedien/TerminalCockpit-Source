import CoreDomain
import Foundation

/// Only a confirmed transition of an observed native goal counts; loading old completed work does not.
struct NativeGoalFinishTracker {
    private struct Seen {
        let marker: String
        var wasActive: Bool
        var completed: Bool
    }

    private var seen: [SessionID: Seen] = [:]

    mutating func observe(sessionID: SessionID, marker: String?, status: String?) -> Bool {
        guard let status else { return false }
        guard let marker else {
            seen[sessionID] = nil
            return false
        }
        var current = seen[sessionID].flatMap { $0.marker == marker ? $0 : nil }
            ?? Seen(marker: marker, wasActive: false, completed: status == "complete")
        current.wasActive = current.wasActive || status == "active"
        let finished = status == "complete" && current.wasActive && !current.completed
        current.completed = current.completed || status == "complete"
        seen[sessionID] = current
        return finished
    }

    mutating func retain(_ sessions: Set<SessionID>) {
        seen = seen.filter { sessions.contains($0.key) }
    }
}
