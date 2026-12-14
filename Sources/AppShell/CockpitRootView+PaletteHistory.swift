import CoreDomain
import Foundation
import ProjectFeature
import SessionInsightFeature

extension CockpitRootView {
    /// History hits as palette rows, resolved against the current workspace and projects.
    func paletteHistoryTargets(_ hits: [SessionHistoryHit]) -> [CockpitPaletteTarget] {
        CockpitPaletteHistoryTargets.targets(
            for: hits,
            sessions: allWorkspaceSessions.map {
                CockpitPaletteHistorySession(
                    sessionID: $0.id.rawValue, nativeID: $0.threadID, name: $0.session, project: $0.project,
                )
            },
            projects: projectController.projects.map {
                CockpitPaletteProjectFacts(projectID: $0.id.rawValue, name: $0.name, path: $0.canonicalPath)
            },
        )
    }

    /// A running session, or an open tile in the main window, is focused like a palette session
    /// target. Any other workspace session opens its existing history, which offers reopening it, so
    /// a hit does not resume a closed session by itself. A hit outside the workspace opens the
    /// project's threads to reopen it (Codex) or the project (Claude).
    func openPaletteHistoryTarget(_ target: CockpitPaletteTarget) {
        guard target.isEnabled else { return }
        switch target.kind {
        case .historySession:
            guard let session = allWorkspaceSessions.first(where: { $0.id.rawValue == target.targetID }) else { return }
            selectedSessionID = session.id.rawValue
            if runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
                || isPrimaryWindow && workspaceTiles.isVisible(session.id) {
                focus(session)
                return
            }
            if WorkspaceSessionFilter.apply(to: [session], destination: destination, query: "").isEmpty {
                destination = .allProjects
            }
            openSessionHistory()
        case .historyProject:
            guard let project = projectController.projects.first(where: { $0.id.rawValue == target.targetID })
            else { return }
            if target.opensThreadBrowser {
                projectSessionBrowser = project
            } else {
                destination = .project(project.id)
            }
        case .question, .session, .project:
            return
        }
    }
}
