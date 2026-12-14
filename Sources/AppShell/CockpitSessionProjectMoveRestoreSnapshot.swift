import CoreDomain
import Foundation
import PersistenceAPI

/// Restoring a window must not publish an old workspace over an already live move result.
enum CockpitSessionProjectMoveRestoreSnapshot {
    struct Capture {
        let sessions: [WorkspaceSession]
        let primary: Bool
        let windowID: UUID
        let primaryWindowID: UUID?
        let generation: UInt64
    }

    static func matches(_ current: [WorkspaceSession], _ expected: [WorkspaceSession]) -> Bool {
        guard current.count == expected.count, Set(current.map(\.id)).count == current.count,
              Set(expected.map(\.id)).count == expected.count else { return false }
        let indexed = Dictionary(uniqueKeysWithValues: expected.map { ($0.id, $0) })
        return current.allSatisfy { session in
            guard let original = indexed[session.id] else { return false }
            return SessionGoalBinding(session) == SessionGoalBinding(original)
                && session.persistedReference == original.persistedReference
        }
    }
}

struct CockpitSessionProjectMoveRestoredBuild {
    let build: WorkspaceRestoreBuildResult
    let capture: CockpitSessionProjectMoveRestoreSnapshot.Capture
    var sessions: [WorkspaceSession] {
        build.sessions
    }
}

extension CockpitRootView {
    func publishSessionProjectMoveRestoredWorkspace(
        _ build: WorkspaceRestoreBuildResult, restored: CockpitRestoredWorkspace,
        expected: CockpitSessionProjectMoveRestoreSnapshot.Capture,
    ) async -> CockpitSessionProjectMoveRestoredBuild? {
        do {
            return try await SessionProjectMoveWorkspaceMutation.shared.withMutation {
                // Archived sessions count: they are persisted closed tiles like any other.
                guard sessionProjectMoveRestoreCaptureIsCurrent(expected),
                      CockpitSessionProjectMoveRestoreSnapshot.matches(allWorkspaceSessions, expected.sessions),
                      allWorkspaceSessions.isEmpty
                      || CockpitSessionProjectMoveRestoreSnapshot.matches(allWorkspaceSessions, build.sessions) else {
                    presentSessionProjectMoveRestoreConflict()
                    return nil
                }
                if allWorkspaceSessions.isEmpty, isPrimaryWindow || windowRegistry.registeredWindowIDs.isEmpty {
                    windowRegistry.replaceAllSessions(build.sessions)
                }
                // Preserve existing live descriptors and their in-memory history.
                let published = allWorkspaceSessions
                workspaceTiles = WorkspaceTileCollection(workspace: restored.workspace, sessions: published)
                await assignWorkspaceSessions()
                guard sessionProjectMoveRestoreCaptureIsCurrent(expected),
                      CockpitSessionProjectMoveRestoreSnapshot.matches(allWorkspaceSessions, published) else {
                    presentSessionProjectMoveRestoreConflict()
                    return nil
                }
                return CockpitSessionProjectMoveRestoredBuild(
                    build: .init(sessions: published, rejectedReferenceCount: build.rejectedReferenceCount),
                    capture: expected,
                )
            }
        } catch {
            presentSessionProjectMoveRestoreConflict()
            return nil
        }
    }

    func sessionProjectMoveRestoreCaptureIsCurrent(
        _ capture: CockpitSessionProjectMoveRestoreSnapshot.Capture,
    ) -> Bool {
        capture.primary == isPrimaryWindow && capture.windowID == currentWindowID
            && capture.primaryWindowID == windowRegistry.registeredWindowIDs.first
            && capture.generation == CockpitSessionProjectMoveControl.generation
    }

    func presentSessionProjectMoveRestoreConflict() {
        projectNotice = ProjectNotice(
            title: "Workspace hat sich während der Wiederherstellung geändert",
            message: "Die aktuellen Sessionbindungen bleiben erhalten. Öffne das Fenster erneut, um sie neu zu laden.",
        )
    }
}
