import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation

/// What one stop covers: a session, with its workers unless the user deselects them, or a project
/// with all its sessions and workers.
enum CockpitStopScope: Hashable, Sendable {
    case session(SessionID, includesWorkers: Bool)
    case project(ProjectID)

    var project: ProjectID? {
        if case let .project(id) = self {
            return id
        }
        return nil
    }

    /// The tiles this stop locks and stops: the session and its workers (transitively), or every open
    /// tile and worker of the project.
    func sessions(open: [(id: SessionID, project: ProjectID)], links: [SessionID: WorkerLink]) -> Set<SessionID> {
        switch self {
        case let .session(id, includesWorkers):
            var result: Set<SessionID> = [id]
            guard includesWorkers else { return result }
            var frontier = [id]
            while let parent = frontier.popLast() {
                for (worker, link) in links where link.parent == parent && result.insert(worker).inserted {
                    frontier.append(worker)
                }
            }
            return result
        case let .project(project):
            let tiles = open.filter { $0.project == project }.map(\.id)
            let workers = links.filter { $0.value.projectID == project }.map(\.key)
            return Set(tiles + workers)
        }
    }

    /// A scheduled run aimed at a stopped tile or project waits until the user resumes it.
    @MainActor
    static func pauses(_ target: ScheduledTarget, latch: CockpitScopeStopLatch) -> Bool {
        switch target {
        case let .session(session): latch.blocks(session: session.sessionID, project: session.projectID)
        case let .project(project): latch.isStopped(project: project)
        case let .orchestrator(project): project.map { latch.isStopped(project: $0) } ?? false
        }
    }
}

/// The stop the user is asked to confirm, and the outcome of the last one.
@MainActor
@Observable
final class CockpitScopeStopCenter {
    struct Request: Identifiable, Equatable {
        let id = UUID()
        let scope: CockpitStopScope
        let title: String
        let sessions: Int
        let workers: Int
        let processes: Int
        let schedules: Int
    }

    struct Outcome: Equatable {
        let title: String
        let stopped: [String]
        let paused: Int
        let failed: Int
        let persistenceFailed: Bool
    }

    static let shared = CockpitScopeStopCenter()
    var pending: Request?
    var outcome: Outcome?
    private(set) var stopping: [CockpitStopScope: Set<SessionID>] = [:]
    /// Read-only fallback after a restart, when no terminal buffer is materialized yet.
    @ObservationIgnored var history: @MainActor (WorkspaceSession) async throws -> String = { _ in "" }

    func begin(_ scope: CockpitStopScope, sessions: Set<SessionID>) -> Bool {
        CockpitScopeStopLatch.shared.revokeAutoParks(sessions: sessions, project: scope.project)
        guard stopping[scope] == nil,
              !stopping.contains(where: { entry in
                  !entry.value.isDisjoint(with: sessions)
                      || (scope.project != nil && entry.key.project == scope.project)
              }) else { return false }
        CockpitSessionProjectMoveStopFence.invalidate(sessions: sessions, project: scope.project)
        stopping[scope] = sessions
        return true
    }

    func end(_ scope: CockpitStopScope) {
        stopping[scope] = nil
    }

    /// A stop owns its original targets until all asynchronous termination actions finish.
    func blocksRestore(session: SessionID, project: ProjectID) -> Bool {
        stopping.contains { $0.value.contains(session) || $0.key.project == project }
    }

    func isStopping(_ scope: CockpitStopScope) -> Bool {
        switch scope {
        case let .project(project): stopping.keys.contains { $0.project == project }
        case let .session(session, _): stopping.values.contains { $0.contains(session) }
        }
    }
}
