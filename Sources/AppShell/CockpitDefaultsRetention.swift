import CockpitInboxFeature
import CoreDomain
import Foundation
import os
import PersistenceAPI

/// Keeps the cockpit's user defaults bounded. Every collection that belongs to one session loses the
/// entries of sessions the workspace no longer has; path- and delegation-keyed collections lose the
/// entries whose owner is gone. One pass runs after the workspace is restored and after a tile is
/// removed, so nothing accumulates silently.
///
/// The cause was a missing rule, not one oversized key: closing, archiving and cleaning up a tile
/// removed the session from the workspace but left its worker link, role, predecessors, sizes and
/// receipts behind. macOS refuses a defaults write of 4 MB and more, so the largest collection
/// (`cockpit.sessions.worker-links`, 2.69 MB of 4.8 MB) finally lost every write.
///
/// A new session-keyed collection belongs here with one line; its own `retain` decides what a live
/// session still needs.
@MainActor
enum CockpitDefaultsRetention {
    /// What the workspace still has: its sessions and its projects.
    struct Live: Equatable {
        /// The sessions the workspace shows, closed tiles included.
        var workspace: Set<SessionID>
        /// Sessions the app still refers to without showing them: a remembered runtime, a restart
        /// goal, the coordinator's tasks and packages.
        var referenced: Set<SessionID> = []
        /// nil when the project list is not knowledge (a failed load): project-keyed rules stay off,
        /// because an empty list would retire every project's worktrees and view sizes.
        var projects: Set<ProjectID>?
        /// Project id → its canonical root, for the worktree reachability rule.
        var projectRoots: [ProjectID: String] = [:]
        /// Leads whose open campaign still needs a finished worker's report as evidence.
        var campaignParents: Set<SessionID> = []
        /// Delegations whose report file still waits for delivery: their worker binding is its recipient
        /// proof, so it stays until the report went out (48 reports waited since 13.11.2026 without one).
        var pendingReports: Set<String> = []
        /// Workers whose tile is gone but whose relaunch is still to come (`CockpitWorkerRecovery`):
        /// their restart entry is what marks them lost, so it stays until the relaunch ran out.
        var awaitingRelaunch: Set<SessionID> = []

        var sessions: Set<SessionID> {
            workspace.union(referenced)
        }
    }

    /// What a start proved before anything may be retired. A workspace that could not be read knows
    /// nothing about which sessions are gone; a failed read returns an empty workspace, and sweeping
    /// it would delete every link, input, approval, role, predecessor and restart entry — exactly the
    /// state the recommended second restore attempt needs.
    struct Admission: Equatable {
        var didRestoreWorkspace: Bool
        var workspaceRestoreFailed: Bool
        var sessionCount: Int
        var didLoadProjects: Bool

        var permits: Bool {
            didRestoreWorkspace && !workspaceRestoreFailed && sessionCount > 0
        }

        /// Project-keyed rules need a successful project load as well.
        var permitsProjects: Bool {
            permits && didLoadProjects
        }
    }

    /// The stores one pass works on. Tests bring their own suites and instances; the app uses the
    /// shared ones, so pruning keeps their in-memory state and their files in step.
    struct Collections {
        var links: CockpitWorkerLinks
        var roles: CockpitSessionRoles
        var minimized: CockpitMinimizedSessions
        var results: CockpitSessionResults
        var reopenProtection: CockpitWorkerReopenProtection
        var restStarts: CockpitWorkerRestStarts
        var defaults: UserDefaults

        @MainActor
        static func shared(defaults: UserDefaults = .cockpit) -> Collections {
            Collections(
                links: .shared, roles: .shared, minimized: .shared, results: .shared,
                reopenProtection: .shared, restStarts: .shared, defaults: defaults,
            )
        }
    }

    /// Runs only what the start proved: a failed or empty restore retires nothing.
    @discardableResult
    static func sweepIfPermitted(
        _ admission: Admission, _ live: @autoclosure () -> Live, _ collections: Collections? = nil,
        existing: Set<String> = [], probed: Set<String>? = nil,
    ) -> [String: Int] {
        guard admission.permits else {
            logSkipped(admission)
            return [:]
        }
        var live = live()
        if !admission.permitsProjects {
            live.projects = nil
        }
        return sweep(live, collections, existing: existing, probed: probed)
    }

    /// Prunes every listed collection; the result names how many entries each key dropped.
    @discardableResult
    static func sweep(
        _ live: Live, _ collections: Collections? = nil, existing: Set<String> = [], probed: Set<String>? = nil,
    ) -> [String: Int] {
        let collections = collections ?? .shared()
        let defaults = collections.defaults
        var pruned: [String: Int] = [:]
        pruned[CockpitWorkerLinks.key] = collections.links.retain(
            sessions: live.sessions, keepingParents: live.campaignParents, pending: live.pendingReports,
        )
        pruned[CockpitOrchestratorWorkers.key] = CockpitOrchestratorWorkers.retain(
            sessions: live.sessions, keepingDelegations: live.pendingReports, defaults: defaults,
        )
        // A rest start is keyed by delegation, not by session: it stays while its delegation exists.
        pruned[CockpitWorkerRestStarts.key] = retainedRestStarts(collections, defaults: defaults)
        collections.reopenProtection.retain(links: collections.links.links)
        pruned[CockpitSessionRoles.key] = collections.roles.retain(sessions: live.sessions)
        pruned[CockpitTilePredecessors.key] = CockpitTilePredecessors.retain(
            sessions: live.sessions, defaults: defaults,
        )
        pruned[CockpitViewTileLayouts.key] = CockpitViewTileLayouts.retain(
            sessions: live.sessions, projects: live.projects, defaults: defaults,
        )
        pruned[ClaudeMigrationReceipts.key] = ClaudeMigrationReceipts.retain(
            sessions: live.sessions, defaults: defaults,
        )
        if let projects = live.projects {
            pruned[CockpitWorktrees.key] = CockpitWorktrees.retain(
                projects: projects, projectRoots: live.projectRoots, defaults: defaults, existing: existing,
                probed: probed,
            )
        }
        pruned[CockpitClosedTiles.key] = CockpitClosedTiles.retain(sessions: live.sessions, defaults: defaults)
        pruned[CockpitProviderOrigins.key] = CockpitProviderOrigins.retain(
            sessions: live.sessions, defaults: defaults,
        )
        retainCoreCollections(live: live, collections: collections, defaults: defaults, into: &pruned)
        return pruned.filter { $0.value > 0 }
    }

    private static func retainCoreCollections(
        live: Live, collections: Collections, defaults: UserDefaults, into pruned: inout [String: Int],
    ) {
        pruned[CockpitMinimizedSessions.key] = collections.minimized.retain(sessions: live.sessions)
        pruned[CockpitSessionResults.key] = collections.results.retain(sessions: live.sessions)
        pruned[CockpitInstructionReceipts.key] = CockpitInstructionReceipts.retain(
            sessions: live.sessions, defaults: defaults,
        )
        // A restart entry needs a tile to resume, or a lost worker's relaunch still to come;
        // without either every start carried it again.
        pruned[CockpitRunningSessionMemory.key] = CockpitRunningSessionMemory.retain(
            sessions: live.workspace.union(live.awaitingRelaunch), defaults: defaults,
        )
        pruned[CockpitSessionAgentModes.key] = CockpitSessionAgentModes.retain(
            sessions: live.sessions, defaults: defaults,
        )
    }

    private static func retainedRestStarts(
        _ collections: Collections, defaults: UserDefaults,
    ) -> Int {
        var delegations = Set(collections.links.links.values.map(\.delegationID))
        delegations.formUnion(CockpitOrchestratorWorkers.all(defaults).keys)
        let before = collections.restStarts.starts.count
        collections.restStarts.retain(delegations)
        return before - collections.restStarts.starts.count
    }

    private static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "defaults")

    /// Keys and counts only; the stored contents stay private.
    static func log(_ pruned: [String: Int]) {
        guard !pruned.isEmpty else { return }
        let summary = pruned.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        logger.notice("defaults pruned: \(summary, privacy: .public)")
    }

    /// Nothing is retired after a start that could not prove which sessions exist.
    static func logSkipped(_ admission: Admission) {
        let restored = admission.didRestoreWorkspace
        let failed = admission.workspaceRestoreFailed
        let sessions = admission.sessionCount
        let projects = admission.didLoadProjects
        logger.notice(
            """
            defaults not pruned: restored \(restored, privacy: .public) failed \(failed, privacy: .public) \
            sessions \(sessions, privacy: .public) projects \(projects, privacy: .public)
            """,
        )
    }
}

extension CockpitRootView {
    /// Every session the app still refers to: the workspace, a remembered runtime, a restart goal and
    /// the coordinator's tasks and packages. A tile that left all of them is gone for good.
    var liveSessionIDs: Set<SessionID> {
        liveDefaultsSessions.sessions
    }

    /// What this start proved, before any collection may be retired.
    var defaultsAdmission: CockpitDefaultsRetention.Admission {
        CockpitDefaultsRetention.Admission(
            didRestoreWorkspace: persistenceController.didRestore,
            workspaceRestoreFailed: persistenceController.restoreFailure != nil,
            sessionCount: allWorkspaceSessions.count,
            didLoadProjects: projectController.didLoadProjects,
        )
    }

    /// The workspace set, what refers to a session without showing it, and the evidence an open
    /// campaign still needs.
    var liveDefaultsSessions: CockpitDefaultsRetention.Live {
        var referenced = Set(CockpitRunningSessionMemory.load().map(SessionID.init(rawValue:)))
        referenced.formUnion(CockpitRunningSessionMemory.goalsToResume().map(SessionID.init(rawValue:)))
        referenced.formUnion(CockpitRunningSessionMemory.pendingActiveGoals)
        var campaignParents = Set<SessionID>()
        if let orchestration {
            for task in orchestration.state.tasks {
                if let owner = task.responsibleSession?.sessionID {
                    referenced.insert(owner)
                }
                if let linked = task.workflow?.linkedSession?.sessionID {
                    referenced.insert(linked)
                }
                for session in task.involvedSessions {
                    referenced.insert(session.sessionID)
                }
            }
            for package in orchestration.state.workPackages {
                referenced.insert(package.owner.sessionID)
            }
            // A finished worker's report stays evidence while its lead's campaign is open.
            for campaign in orchestration.state.projectLeadCampaigns ?? [] where campaign.status != .completed {
                for delivery in campaign.deliveries where delivery.status != .completed {
                    if let sessionID = delivery.binding?.sessionID {
                        campaignParents.insert(sessionID)
                    }
                }
            }
        }
        let projects = projectController.projects
        // Archived sessions are live: their links, close dates and roles must survive the sweep.
        let workspace = Set(allWorkspaceSessions.map(\.id))
        return CockpitDefaultsRetention.Live(
            workspace: workspace,
            referenced: referenced,
            projects: Set(projects.map(\.id)),
            projectRoots: Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.canonicalPath) }),
            campaignParents: campaignParents,
            awaitingRelaunch: workersAwaitingRelaunch(workspace: workspace),
        )
    }

    /// Startup and tile removal both land here: what no live session can use leaves the defaults.
    /// Only the worktree rule needs the file system; its existence probe runs off the main thread.
    /// The snapshot is taken after the probe: a worker or worktree added while it ran is live, and a
    /// worktree registered meanwhile was not probed and stays.
    func pruneRetiredDefaultsEntries() async {
        guard isPrimaryWindow else { return }
        let probePaths = defaultsAdmission.permitsProjects
            ? CockpitWorktrees.probePaths(projectRoots: liveDefaultsSessions.projectRoots)
            : []
        let existing = await ProjectReachability.existingPaths(probePaths)
        let inbox = DelegationInbox.standard
        let pendingReports = await Task.detached(priority: .utility) { inbox.pendingReportDelegationIDs() }.value
        var live = liveDefaultsSessions
        live.pendingReports = pendingReports
        CockpitDefaultsRetention.log(
            CockpitDefaultsRetention.sweepIfPermitted(defaultsAdmission, live, existing: existing, probed: probePaths),
        )
    }

    /// Linked and unlinked workers a lost-worker pass may still start again.
    private func workersAwaitingRelaunch(workspace: Set<SessionID>) -> Set<SessionID> {
        let remembered = CockpitRunningSessionMemory.load()
        let links = CockpitWorkerLinks.shared
        var workers = Set(links.links.keys.filter {
            CockpitWorkerRecovery.awaitsRelaunch($0, links: links, sessions: workspace, remembered: remembered)
        })
        for record in NativeInstructionJournal.shared.waitingRecords()
            where CockpitWorkerRecovery.isLostUnlinked(record.receipt, sessions: workspace, remembered: remembered) {
            workers.insert(record.receipt.target.sessionID)
        }
        return workers
    }
}
