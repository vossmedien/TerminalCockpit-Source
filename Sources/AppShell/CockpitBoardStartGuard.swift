import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI

/// TC#303: what a board start checks itself before it writes a request. The click and the overdue start
/// (TC#255) write through the external delegation path, which has no requester: the project stop came only
/// once the app planned the request, and the file lease never, as `admitWorker` compares owned files only
/// for a start with a parent session. Both refusals now come before anything is written, in the words
/// `cockpit_delegate` uses. An external request with `ticket` takes the file check in `admitBoardTicket`
/// (its project stop comes first there). A bound lead's request is not checked here: its own path runs
/// `dropsDelegation` (project and lead stop) and `admitWorker` (owned files) already.
@MainActor
struct CockpitBoardStartGuard {
    let projects: [PersistedProject]
    let latch: CockpitScopeStopLatch
    /// The live writer claims of a project, as `cockpit_delegate`'s admission reads them.
    let writers: (ProjectID) -> [WorkerAdmission.Running]
    /// The session behind a claim, for the refusal's owner.
    let session: (String) -> SessionID?
    /// TC#309: the lead's board-start pause and mandatory rules per project.
    var settings: CockpitBoardStartSettings = .shared

    var folders: [String] {
        projects.map(\.canonicalPath)
    }

    /// The registered project's stop, then the lead's board-start pause (TC#309), checked before the
    /// board or the issue is read. Click and overdue start both pass here.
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

    /// The worker's briefing: the project's mandatory rules verbatim ahead of the issue (TC#309).
    func briefing(_ folder: String, _ body: String) -> String {
        guard let project = project(of: folder) else { return body }
        return settings.briefing(body, project: project.id)
    }

    /// Whether the registered project of `folder` is stopped; the board-start pause does not count here, so
    /// the intake pass (TC#303) skips only a stopped project.
    func projectStopped(folder: String) -> Bool {
        project(of: folder).map { latch.isStopped(project: $0.id) } ?? false
    }

    /// The overlap of `files` with a running writer of the folder's project, refused as `cockpit_delegate`
    /// refuses it; `delegation`'s own unparented claim does not count (`externalWriterOverlap`). A start that
    /// names no files has nothing to compare and is not refused here (TC#333 refuses it before).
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
            // Live linked and external writers plus journal launches (TC#303), as `cockpit_delegate` reads them.
            writers: { externalWriterClaims(in: $0) },
            session: { externalWriterSession($0) },
        )
    }
}

extension CockpitBoardStart {
    /// TC#36: the identity `board-start` is the user's own "Starten" click and nothing else. A request that
    /// carries it, in any casing, without being the one a click of this run wrote starts nothing: a file
    /// put into the shared inbox, a click's request changed there, or one an earlier run left behind.
    /// False for every other request. The delegation path asks with `planning` before it plans an
    /// external request (the click's passes once), and without it where an approved start is resumed.
    nonisolated static func isUnclicked(_ request: DelegationRequest, planning: Bool = false) -> Bool {
        request.externalAgentID?.caseInsensitiveCompare(agentID) == .orderedSame
            && !CockpitUserStartedDelegations.wrote(request, planning: planning)
    }
}
