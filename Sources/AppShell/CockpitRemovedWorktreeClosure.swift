import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// One reported worker whose worktree is gone, from its link or an external agent's receipt.
struct RemovedWorktreeWorker: Equatable {
    var delegationID: String
    var reportedAt: Date?
    var outcome: DelegationOutcome?
    var accepted = false
    var branch: String?
    var repository: String?
    /// When the delegation started: a commit older than this proves no work of the worker.
    var startedAt: Date?
    /// False for a link-less worker, whose branch name is only derived from its folder.
    var branchNameIsProven = true
    /// An external agent's worker, which has no link: its report must have settled.
    var isExternal = false
}

/// A worker tile whose own worktree is gone but that never reported: only Git decides whether its
/// work reached the project's default branch. Nothing is deleted for it.
struct MissingWorktree: Equatable {
    var delegationID: String
    var branch: String?
    /// The last commit a link, a handback or the completion book named.
    var commit: String?
    var isIntegrated = false
    /// The branch never carried a commit of its own: no work is proven, not a failed integration.
    var hasNoOwnWork = false
    /// Why Git could not prove the integration; the tile names it.
    var reason = ""
}

/// A reported worker whose worktree was removed while its tile stayed open (projectx 2C1E15 and 93CFEC,
/// 24.10.2026: "Fehler" with "kein Git-Stand"). Nothing failed: the work was handed back and its folder
/// integrated or cleaned up. The tile counts as finished and closes through the existing tile lifecycle;
/// history and goal stay, as for a worktree found missing at restore (`workingDirectoryRemoved`).
///
/// A worker that integrates and removes its worktree and branch itself stays alive in the deleted folder
/// (build 1768: every such tile "fertig" for hours), so a running CLI cannot hold the tile: once it
/// rests, the close delay ends it like any finished worker. Git decides only what could still be lost:
/// a branch of its own that never reached the default branch. A missing branch in a readable repository
/// is the cleanup itself, an unreadable repository proves nothing.
@MainActor
enum CockpitRemovedWorktrees {
    enum Result: Equatable {
        case cleanedUp
        case unintegrated(String)
        case unreadable(String)
    }

    /// Worker tiles whose own worktree was missing at the last pass.
    static var removed: Set<SessionID> = [] {
        didSet { CockpitSessionFactsInputs.changed(oldValue, removed) } // a session facts input
    }

    /// Of those, the tiles that never reported and whose work Git does not prove integrated.
    static var missing: [SessionID: MissingWorktree] = [:]
    /// Of those, the ones that reported: their work is done, so a CLI still running there is no failure.
    /// Without this the six PS5ModBridge/Mind-Body-Compass tiles stood on "Fehler" (25.10.2026), never
    /// counted as quiet for idle deactivation and so never stopped and closed.
    static var reported: Set<SessionID> = [] {
        didSet { CockpitSessionFactsInputs.changed(oldValue, reported) } // a session facts input
    }

    /// Only a worker's own worktree counts, never a project folder or a shared checkout.
    static func isOwnWorktree(_ session: WorkspaceSession, link: WorkerLink?) -> Bool {
        guard let worktree = link?.worktree else { return false }
        return URL(fileURLWithPath: worktree).standardizedFileURL
            == URL(fileURLWithPath: session.path).standardizedFileURL
    }

    /// An external agent's worker has no link (PS5ModBridge and Mind-Body-Compass, 25.10.2026: six reported
    /// tiles stayed open on removed worktrees). Its worktree is named after the delegation,
    /// `<repo>-<provider>-<id>` or with a collision suffix `-<n>` (`GitWorktrees.plan`).
    static func delegationID(ofWorktree path: String) -> String? {
        var parts = URL(fileURLWithPath: path).lastPathComponent.split(separator: "-").map(String.init)
        if parts.count > 1, let last = parts.last, !last.isEmpty, last.count < 4, last.allSatisfy(\.isNumber) {
            parts.removeLast()
        }
        guard let id = parts.last, id.count == 8, id.allSatisfy(\.isHexDigit) else { return nil }
        return id
    }

    /// Only a reported receipt bound to this very tile, started elsewhere than in its worktree, counts.
    static func isReportedExternalWorker(_ session: WorkspaceSession, receipt: ExternalDelegationReceipt?) -> Bool {
        guard let receipt, receipt.state == .reported,
              receipt.sessionID?.lowercased() == session.id.rawValue.uuidString.lowercased() else { return false }
        return URL(fileURLWithPath: receipt.workingDirectory).standardizedFileURL
            != URL(fileURLWithPath: session.path).standardizedFileURL
    }

    /// Right after a start the old CLI still lives on the terminal host and the first pass is minutes away:
    /// 21 finished workers stood on "Fehler" until it closed them (build 1773). A tile found without its
    /// folder that reported, or an external agent's worktree tile whose receipt that pass still reads,
    /// is finished from the first frame.
    static func finishedAtRestore(_ session: WorkspaceSession, link: WorkerLink?) -> Bool {
        guard session.hasRemovedWorkingDirectory else { return false }
        return link?.reported ?? (delegationID(ofWorktree: session.path) != nil)
    }

    /// Only a visible, reported tile; everything else is not this rule's.
    static func applies(link: WorkerLink, visible: Bool) -> Bool {
        link.reported && visible
    }

    /// What needs no Git: a CLI at work, and the close delay since the report or a later input.
    static func hold(
        _ worker: RemovedWorktreeWorker, resting: Bool, lastInput: Date?, delay: TimeInterval, now: Date,
    ) -> String? {
        guard resting else { return "Worker arbeitet oder wartet" }
        guard delay.isFinite, delay >= 0 else { return "keine gültige Schließfrist" }
        let closesAt = CockpitRootView.workerClosesAt(
            reportedAt: worker.reportedAt ?? .distantPast, focusedAt: nil, lastInput: lastInput, delay: delay,
        )
        return now >= closesAt ? nil : "Frist bis \(closesAt.formatted(date: .omitted, time: .shortened))"
    }

    static func result(_ integration: GitWorkerIntegration) -> Result {
        switch integration {
        case .integrated, .branchMissing: .cleanedUp
        case let .notIntegrated(reason): .unintegrated(reason)
        case let .unknown(reason): .unreadable(reason)
        }
    }

    /// Commits that never reached the default branch, or a result Git cannot read, keep the tile until
    /// someone decides, whatever the worker reported. A lead's acceptance is that decision (its push follows
    /// on its side), and a worker aborted on request left no result to protect.
    static func hold(after result: Result, worker: RemovedWorktreeWorker) -> String? {
        let decided = worker.accepted || worker.outcome == .cancelled
        return switch result {
        case .cleanedUp: nil
        case let .unreadable(reason): decided ? nil : "Ergebnis nicht prüfbar: \(reason)"
        case let .unintegrated(reason): decided ? nil : "Ergebnis noch nicht integriert: \(reason)"
        }
    }

    /// Without a branch or repository nothing proves the cleanup, only Git's own answer does.
    static func result(
        branch: String?, repository: String?, executor: any GitCommandExecuting,
    ) async -> Result {
        guard let branch else { return .unreadable("Branch unbekannt") }
        guard let repository else { return .unreadable("Projekt unbekannt") }
        let url = URL(fileURLWithPath: repository)
        guard await (try? GitWorkspaceService(executor: executor).inspect(url)) != nil else {
            return .unreadable("Projektordner nicht lesbar")
        }
        return await result(GitParallelWork.workerIntegration(branch: branch, repository: url, executor: executor))
    }

    /// An external worker's own project: its caller's cwd lies elsewhere when it named a `target_project`,
    /// and that folder knows neither the worker's branch nor its commits.
    static func repository(project: ProjectID?, in projects: [PersistedProject], caller: String) -> String {
        projects.first { $0.id == project }?.canonicalPath ?? caller
    }

    /// `<repo>-<provider>-<id>` belongs to `cockpit/<provider>-<id>` (`GitWorktrees.plan`).
    static func branch(ofWorktree path: String, repository: String) -> String? {
        let folder = URL(fileURLWithPath: path).lastPathComponent
        let prefix = URL(fileURLWithPath: repository).lastPathComponent + "-"
        guard folder.hasPrefix(prefix), folder.count > prefix.count else { return nil }
        return "cockpit/" + folder.dropFirst(prefix.count)
    }

    /// The project folder itself and every other checkout never count; a worker's own worktree follows
    /// the plan's sibling shape `<repo>-<name>` (`GitWorktrees.plan`).
    static func isWorkerWorktree(_ session: WorkspaceSession, link: WorkerLink?, repository: String) -> Bool {
        if isOwnWorktree(session, link: link) {
            return true
        }
        let folder = URL(fileURLWithPath: session.path).standardizedFileURL
        guard folder != URL(fileURLWithPath: repository).standardizedFileURL else { return false }
        let prefix = URL(fileURLWithPath: repository).lastPathComponent + "-"
        let name = folder.lastPathComponent
        guard name.hasPrefix(prefix), name.count > prefix.count else { return false }
        return name.dropFirst(prefix.count).allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}
