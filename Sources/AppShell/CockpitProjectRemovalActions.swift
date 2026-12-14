import CoreDomain
import Foundation
import PersistenceAPI

extension CockpitRootView {
    func removeProject(_ project: PersistedProject) {
        guard requirePrimaryWindow() else { return }
        Task {
            let projectSessions = allWorkspaceSessions.filter { $0.projectID == project.id }
            guard await stopSessionsBeforeProjectRemoval(projectSessions) else { return }
            guard await projectController.remove(project) else { return }
            removeProjectRuntimeState(project, sessions: projectSessions)
            pendingRemoval = nil
        }
    }

    func projectRemovalImpact(_ project: PersistedProject) -> ProjectRemovalImpact {
        let sessions = allWorkspaceSessions.filter { $0.projectID == project.id }
        let running = sessions.filter {
            runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
        }
        return ProjectRemovalImpact(
            sessionCount: sessions.count,
            runningProcessCount: running.count,
        )
    }
}

private extension CockpitRootView {
    func stopSessionsBeforeProjectRemoval(_ sessions: [WorkspaceSession]) async -> Bool {
        do {
            for session in sessions {
                if let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning {
                    try await runtime.lifecycle.stop()
                }
            }
            return true
        } catch {
            showSessionErrorMessage(
                String(localized: "Mindestens ein lokaler Prozess konnte nicht sauber beendet werden. ", bundle: .main)
                    + String(
                        localized: "Das Projekt wurde deshalb nicht entfernt. \(error.localizedDescription)",
                        bundle: .main,
                    ),
            )
            return false
        }
    }

    func removeProjectRuntimeState(
        _ project: PersistedProject,
        sessions: [WorkspaceSession],
    ) {
        for session in sessions {
            runtimeStore.remove(session.id)
            windowRegistry.release(session.id, for: currentWindowID)
            sessionTileLayouts[session.id.rawValue] = nil
        }
        // Archived sessions go too: a kept row would name a project the database no longer has.
        windowRegistry.removeSessions { $0.projectID == project.id }
        workspaceTiles.remove(projectID: project.id)
        if destination == .project(project.id) {
            destination = .allProjects
        }
    }
}
