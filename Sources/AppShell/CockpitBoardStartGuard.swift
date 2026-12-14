import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI

@MainActor
struct CockpitBoardStartGuard {
    let projects: [PersistedProject]
    let latch: CockpitScopeStopLatch
    /// The live writer claims of a project, as `cockpit_delegate`'s admission reads them.
    let writers: (ProjectID) -> [WorkerAdmission.Running]
    /// The session behind a claim, for the refusal's owner.
    let session: (String) -> SessionID?
    var settings: CockpitBoardStartSettings = .shared

    var folders: [String] {
        projects.map(\.canonicalPath)
    }

    func stopRefusal(folder: String) -> String? {
        guard let project = project(of: folder) else { return nil }
        if projectStopped(folder: folder) {
            return String(
                localized: "Projekt \(project.name) ist gestoppt; nichts angelegt. Erst den Stopp aufheben.",
                bundle: .main,
            ) + " " + CockpitScopeStopError.scopeStopped.localizedDescription
        }
        guard settings.isPaused(project.id) else { return nil }
        return String(localized: "Board-Start für \(project.name) ist pausiert; nichts angelegt.", bundle: .main)
            + " " + String(
                localized: "Der Lead gibt ihn mit cockpit_project_update (board_start_paused: false) wieder frei.",
                bundle: .main,
            )
    }

    func briefing(_ folder: String, _ body: String) -> String {
        guard let project = project(of: folder) else { return body }
        return settings.briefing(body, project: project.id)
    }

    func projectStopped(folder: String) -> Bool {
        project(of: folder).map { latch.isStopped(project: $0.id) } ?? false
    }

    func overlapRefusal(folder: String, files: [String], delegation: String = "") -> String? {
        guard !files.isEmpty, let project = project(of: folder) else { return nil }
        return CockpitBoardStart.externalWriterOverlap(
            ownedFiles: files, delegation: delegation, writers: writers(project.id), project: project.name,
            session: session,
        )?.localizedDescription
    }

    private func project(of folder: String) -> PersistedProject? {
        projects.first { $0.canonicalPath == folder }
    }
}

extension CockpitRootView {
    /// The board start's checks over the registered projects, the stop latch and the live writer claims.
    func boardStartGuard() -> CockpitBoardStartGuard {
        CockpitBoardStartGuard(
            projects: projectController.listedProjects, latch: .shared,
            writers: { externalWriterClaims(in: $0) },
            session: { externalWriterSession($0) },
        )
    }
}

extension CockpitBoardStart {
    nonisolated static func isUnclicked(_ request: DelegationRequest, planning: Bool = false) -> Bool {
        request.externalAgentID?.caseInsensitiveCompare(agentID) == .orderedSame
            && !CockpitUserStartedDelegations.wrote(request, planning: planning)
    }
}
