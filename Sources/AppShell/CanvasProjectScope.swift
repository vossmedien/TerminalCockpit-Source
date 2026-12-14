import CompanionAPI
import CoreDomain

/// Project membership from every workspace session, including closed tiles. Display names never
/// establish membership; an unknown session stays unassigned while a project filter is active.
struct CanvasProjectScope: Equatable, Sendable {
    let selectedProjects: Set<ProjectID>
    let sessionProjects: [SessionID: ProjectID]

    func contains(_ sessionID: SessionID) -> Bool {
        guard !selectedProjects.isEmpty else { return true }
        guard let projectID = sessionProjects[sessionID] else { return false }
        return selectedProjects.contains(projectID)
    }

    /// Apply membership before the shared 100-entry window, so newer foreign replies cannot
    /// displace a selected project's older history.
    func filter(history: [CompanionSessionSnapshot]) -> [CompanionSessionHistoryEntry] {
        let sessions = selectedProjects.isEmpty
            ? history : history.filter { contains(SessionID(rawValue: $0.sessionID)) }
        return CompanionSessionHistoryEntry.recent(sessions)
    }

    /// The same window over entries already taken from all sessions (`CanvasHistoryEntryCache`).
    func filter(entries: [CompanionSessionHistoryEntry]) -> [CompanionSessionHistoryEntry] {
        CompanionSessionHistoryEntry.window(
            selectedProjects.isEmpty ? entries : entries.filter { contains(SessionID(rawValue: $0.sessionID)) },
        )
    }

    /// A cross-project event belongs to either actual session endpoint. Keep its full route;
    /// global events without a session endpoint cannot be attributed to a selected project.
    func filter(events: [CanvasEvent]) -> [CanvasEvent] {
        guard !selectedProjects.isEmpty else { return events }
        return events.filter { containsSession(in: $0.from) || containsSession(in: $0.to) }
    }

    private func containsSession(in node: CanvasNodeID?) -> Bool {
        guard let node, case let .session(id) = node else { return false }
        return contains(id)
    }
}
