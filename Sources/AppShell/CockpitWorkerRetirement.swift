import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import GitWorkspaceAdapter
import PersistenceAPI
import ProjectFeature
import ReleaseChannelFeature

/// When a finished worker's tile and worktree may go. Claude leads have no native handback decision
/// (the lead-handback ledger reads Codex turn results only), and `GitParallelWork.isMerged` needs a
/// branch with its own reflog progression in the canonical checkout's HEAD: a worker without changes,
/// or one integrated through another worktree and pushed, was never accepted, so ~80 finished tiles
/// and their worktrees stayed (17.10.2026). Acceptance by integration closes that gap; everything
/// else keeps the existing closure guards.
enum CockpitWorkerRetirement {
    enum Verdict: Equatable {
        case accept
        case keep(String)
    }

    /// Time the lead has to answer a report before a change-free or integrated branch counts as accepted.
    static let acceptanceGrace: TimeInterval = 10 * 60

    /// `worktreeGone`: a closed tile whose worktree went, where a missing branch is the cleanup itself.
    static func acceptance(
        _ link: WorkerLink, integration: GitWorkerIntegration, worktreeClean: Bool?, leadDecision: String?,
        now: Date, worktreeGone: Bool = false,
    ) -> Verdict {
        guard link.reported, link.outcome == .success, let reportedAt = link.reportedAt else {
            return .keep("kein erfolgreicher Report")
        }
        guard now.timeIntervalSince(reportedAt) >= acceptanceGrace else {
            return .keep("Report jünger als 10 Minuten; Lead kann noch Änderungen verlangen")
        }
        guard leadDecision != "changesRequested" else { return .keep("Lead verlangt Änderungen") }
        guard worktreeClean != false else { return .keep("Worktree hat uncommittete Änderungen") }
        if case .branchMissing = integration, worktreeGone {
            return .accept
        }
        guard integration.isIntegrated else { return .keep(integration.reason) }
        return .accept
    }

    /// A completed native goal, or no goal at all once the work was accepted by integration. "unknown"
    /// counts as none for accepted work: it means the transcript tail holds no goal notice at all, which an
    /// active goal would leave there every turn; later turns had pushed the old marker out (27.10.2026).
    static func goalPermitsClosure(_ state: SessionGoalSnapshot.State?, accepted: Bool) -> Bool {
        state == .complete || (accepted && (state == .absent || state == .unknown))
    }

    struct TileFacts: Equatable {
        var isLead = false
        var isFocusedOrSelected = false
        var hasUnsavedInput = false
        var ownsOpenWorkers = false
        var accepted = false
        var goal: SessionGoalSnapshot.State?
    }

    /// A report of abort, failure or timeout: nothing to accept, so only Git's untouched check guards it.
    static func endedWithoutResult(_ link: WorkerLink) -> Bool {
        link.reported && [.cancelled, .failure, .timeout].contains(link.outcome)
    }

    /// The first reason a reported worker's tile stays open; nil when only the existing guards remain.
    static func retentionReason(_ facts: TileFacts) -> String? {
        if facts.isLead {
            return "Projektlead wird nie automatisch geschlossen"
        }
        if !goalPermitsClosure(facts.goal, accepted: facts.accepted) {
            return "Ziel nicht abgeschlossen (\(facts.goal?.rawValue ?? "nicht lesbar"))"
        }
        if facts.isFocusedOrSelected {
            return "Kachel ist ausgewählt oder fokussiert"
        }
        if facts.hasUnsavedInput {
            return "ungesendete Eingabe in der Kachel"
        }
        if facts.ownsOpenWorkers {
            return "eigene Worker sind noch offen"
        }
        return nil
    }

    /// Why the worktree stays although the tile closed; nil when the safe Git removal may run.
    static func worktreeBlocker(
        worktree: String?, branch: String?, repository: String, owners: Int, pendingManifest: Bool, queued: Bool,
    ) -> String? {
        guard let worktree, let branch else { return "kein eigener Worktree" }
        let path = URL(fileURLWithPath: worktree).standardizedFileURL
        if path == URL(fileURLWithPath: repository).standardizedFileURL {
            return "Hauptcheckout"
        }
        if !branch.hasPrefix("cockpit/") {
            return "kein Cockpit-Branch"
        }
        if owners > 0 {
            return "eine offene Session arbeitet in diesem Worktree"
        }
        if pendingManifest {
            return "taskgebundene Artefaktbereinigung ist zuständig"
        }
        if queued {
            return "Branch steht in der Release-Warteschlange"
        }
        return nil
    }
}

extension CockpitRootView {
    /// Only tiles that still exist; Git is read off the main thread by the executor.
    func workerAcceptanceByIntegration(_ worker: SessionID, link: WorkerLink, project: PersistedProject) async -> Bool {
        // An open tile without worktree has its own rule (`CockpitRemovedWorktrees`): no Git, no second reason.
        // A closed one still counts: its parent waits for this acceptance.
        let worktreeGone = CockpitRemovedWorktrees.removed.contains(worker)
        guard let branch = link.branch, allWorkspaceSessions.contains(where: { $0.id == worker }),
              !(worktreeGone && workspaceTiles.isVisible(worker)) else { return false }
        let (integration, clean) = await workerGitState(link, branch: branch, project: project)
        let (inbox, id) = (DelegationInbox.standard, link.delegationID)
        let decision = await Task.detached(priority: .utility) { inbox.sessionReceipt(id: id)?.cost?.leadDecision }
            .value
        switch CockpitWorkerRetirement.acceptance(
            link, integration: integration, worktreeClean: clean, leadDecision: decision, now: Date(),
            worktreeGone: worktreeGone,
        ) {
        case .accept: return true
        case let .keep(reason):
            CockpitWorkerRetention.note(link.delegationID, reason)
            return false
        }
    }

    /// Integration and worktree cleanliness, read again only after the worktree or repository changed;
    /// time and the lead's decision are judged fresh by the caller.
    private func workerGitState(
        _ link: WorkerLink, branch: String, project: PersistedProject,
    ) async -> CockpitWorkerRetention.WorkerGitState {
        let stamp = CockpitGitWorkspace.stamp(of: link.worktree ?? project.canonicalPath), now = Date()
        if let known = CockpitWorkerRetention.workerGitStates.answer(for: link.delegationID, stamp: stamp, now: now) {
            return known
        }
        let executor = CockpitGitWorkspace.executor
        let integration = await GitParallelWork.workerIntegration(
            branch: branch, repository: URL(fileURLWithPath: project.canonicalPath), executor: executor,
        )
        var clean: Bool?, readable = true
        if let worktree = link.worktree, await GitWorktrees.exists(worktree) {
            clean = await GitParallelWork.worktreeIsClean(
                URL(fileURLWithPath: worktree), onBranch: branch, executor: executor,
            )
            readable = clean != nil
        }
        let state = (integration: integration, clean: clean)
        // An unanswered read is no answer: it runs again on the next pass.
        let answered = if case .unknown = integration {
            false
        } else {
            readable
        }
        if answered {
            CockpitWorkerRetention.workerGitStates.record(state, for: link.delegationID, stamp: stamp, at: now)
        }
        return state
    }

    /// The worker's goal: the activity pass's, or for a stopped Claude tile its transcript's.
    func retiringWorkerGoal(_ session: WorkspaceSession) async -> SessionGoalSnapshot? {
        if let cached = cachedSessionGoal(session) {
            return cached
        }
        // An OpenCode goal lives in its goal plugin (ADR 0039, K3); this retiring pass reports it as
        // unknown instead of guessing, and nil once held the tile for good.
        if session.isOpenCodeSession {
            return .init(state: .unknown, objective: nil)
        }
        guard session.isClaudeSession, let conversation = session.threadID.flatMap(UUID.init(uuidString:))
        else { return nil }
        if let read = CockpitWorkerRetention.goalReads[session.id],
           Date().timeIntervalSince(read.at) < CockpitWorkerRetention.goalReadInterval {
            return read.goal
        }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let transcript = await Task.detached(priority: .utility) {
            ClaudeTranscript.read(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                tailBytes: 300_000,
            )
        }.value
        let goal = transcript.map {
            SessionGoalSnapshot(
                state: ClaudeActivityMonitor.goalState($0), objective: $0.achievedGoal ?? $0.goalCondition,
            )
        }
        CockpitWorkerRetention.goalReads[session.id] = (Date(), goal)
        return goal
    }

    /// After an automatic close: `git worktree remove` and `git branch -d`, never forced, only for a
    /// clean branch without unique commits or stash entries; otherwise the precise reason is logged.
    func retireWorkerWorktree(_ session: WorkspaceSession, link: WorkerLink) async {
        guard let project = link.projectID.flatMap({ id in projectController.projects.first { $0.id == id } })
        else { return CockpitWorkerRetention.note(link.delegationID, "Projekt unbekannt; Worktree bleibt") }
        if let kept = await retireWorktree(
            session, delegationID: link.delegationID, repository: project.canonicalPath,
            worktree: link.worktree, branch: link.branch,
        ) {
            tellLeadAboutKeptWorktree(link, reason: kept)
        }
    }

    /// The same for any finished worker: also an external agent's, which has no link. Returns the content
    /// reason a kept worktree stays for (TC#352).
    @discardableResult
    func retireWorktree(
        _ session: WorkspaceSession, delegationID: String, repository: String, worktree: String?, branch: String?,
    ) async -> String? {
        let pending = await (try? CockpitTaskArtifactCleanup.worker.pending())?
            .contains { $0.manifest.sessionID == session.id.rawValue } ?? true
        // Ownership is read after the suspension above; the retiring tile itself counts once reopened.
        let tag = "worker \(delegationID) Inhouse-Werkbank"
        InhouseWorkbenchCleanup.retireInBackground(
            worktree: worktree, branch: branch, repository: repository, owners: worktreeOwners(worktree),
        ) { CockpitOrchestrationLog.logger.notice("\(tag, privacy: .public): \($0, privacy: .public)") }
        return await retireLocalWorktree(
            delegationID: delegationID, repository: repository, worktree: worktree, branch: branch,
            pendingManifest: pending, executor: CockpitGitWorkspace.executor,
        )
    }
}

/// Worktrees whose removal runs right now: no tile attaches to or launches into them meanwhile.
@MainActor
enum CockpitWorktreeRemovalFence {
    private static var removing: Set<String> = []

    static func begin(_ path: String) -> Bool {
        removing.insert(key(path)).inserted
    }

    static func end(_ path: String) {
        removing.remove(key(path))
    }

    static func blocks(_ path: String) -> Bool {
        let target = key(path)
        return removing.contains { target == $0 || target.hasPrefix($0 + "/") }
    }

    static func requireAllowed(_ path: String) throws {
        if blocks(path) {
            throw CancellationError()
        }
    }

    /// Sessions in or below `worktree` that are in use (a visible tile, a live process or a reopen).
    static func owners(of worktree: String, uses: [(path: String, inUse: Bool)]) -> Int {
        let target = key(worktree)
        return uses.count { use in
            let path = key(use.path)
            return use.inUse && (path == target || path.hasPrefix(target + "/"))
        }
    }

    private static func key(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }
}
