import CoreDomain
import Foundation

extension CockpitRootView {
    func recentSessions(matching query: String) -> [WorkspaceSession] {
        let sessions = WorkspaceSessionFilter.apply(to: allWorkspaceSessions, destination: .allProjects, query: query)
        return Array(sessions.sorted { first, second in
            let firstEntry = recentWorkspace.entry(for: .session(first.id))
            let secondEntry = recentWorkspace.entry(for: .session(second.id))
            let firstManual = firstEntry?.isInitialFallback == false
            let secondManual = secondEntry?.isInitialFallback == false
            if firstManual != secondManual {
                return firstManual
            }
            let firstDate = firstEntry?.lastOpenedAt ?? first.displayedActivityAt
            let secondDate = secondEntry?.lastOpenedAt ?? second.displayedActivityAt
            if firstDate != secondDate {
                return firstDate > secondDate
            }
            return first.id.rawValue.uuidString < second.id.rawValue.uuidString
        }.prefix(CockpitRecentWorkspace.maximumRows))
    }

    func selectWorkspaceSession(_ session: WorkspaceSession) {
        selectedSessionID = session.id.rawValue
        recentWorkspace.recordManualOpen(.session(session.id))
    }

    func openRecentSession(_ id: SessionID) {
        guard requirePrimaryWindow(), let session = revivedSession(where: { $0.id == id }) else { return }
        navigate(to: .project(session.projectID))
        if !workspaceTiles.isVisible(id) {
            reopenTile(for: session)
        }
        let running = runtimeStore.runtime(for: id)?.lifecycle.isRunning == true
        focus(running ? session : session.awaitingRestoration())
    }
}
