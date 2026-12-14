import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ReleaseChannelFeature

/// One projection drives both the board counts and its cards. Live work belongs to sessions;
/// selected task records enrich it, but do not define which sessions are working.
/// The projection runs once per dashboard body over all workspace tiles, so every lookup goes
/// through an index built in one pass instead of scanning sessions or tasks per element.
struct OrchestrationDashboardState {
    struct Entry: Identifiable {
        let session: WorkspaceSession
        let status: SessionStatus
        let task: OrchestrationTask?
        var id: SessionID {
            session.id
        }
    }

    var running: [Entry] = []
    var resting: [Entry] = []
    var finished: [Entry] = []
    var proposals: [OrchestrationDecision] = []
    /// Distinct supervised sessions that still match a current, running session (any project).
    var supervisedCount = 0

    init(
        sessions: [WorkspaceSession], tasks: [OrchestrationTask], selected: [OrchestrationSessionIdentity],
        journal: [OrchestrationDecision], policyRevision: Int, project: String?,
        isRunning: (SessionID) -> Bool, status: (SessionID) -> SessionStatus?,
    ) {
        let index = SessionIndex(sessions)
        let selectedSet = Set(selected)
        let current = tasks.filter { task in
            guard !task.isArchived, let source = task.responsibleSession, selectedSet.contains(source),
                  let session = index.first[source.sessionID]
            else { return false }
            return OrchestrationCurrentSession.matches(source, session)
        }
        let latest = Self.latestTasks(current)
        var seen = Set<SessionID>()
        for session in sessions
            where seen.insert(session.id).inserted && (project == nil || session.project == project) {
            let task = latest[session.id]
            let live = isRunning(session.id)
            let state = status(session.id) ?? (live ? .checking : .stopped)
            let entry = Entry(session: session, status: state, task: task)
            if live, state.isBusy {
                running.append(entry)
            } else if task != nil {
                if state == .done || (state == .ready && task?.snapshot.status == .completed) {
                    finished.append(entry)
                } else {
                    resting.append(entry)
                }
            }
        }
        proposals = Self.currentProposals(
            journal, tasks: current, index: index, policyRevision: policyRevision,
            project: project, isRunning: isRunning,
        )
        supervisedCount = Set(selected.filter { identity in
            index.all[identity.sessionID, default: []].contains { OrchestrationCurrentSession.matches(identity, $0) }
                && isRunning(identity.sessionID)
        }.map(\.sessionID)).count
    }

    /// Sessions by ID: the first tile per ID (what a linear `first(where:)` found) and all tiles.
    private struct SessionIndex {
        var first: [SessionID: WorkspaceSession] = [:]
        var all: [SessionID: [WorkspaceSession]] = [:]

        init(_ sessions: [WorkspaceSession]) {
            for session in sessions {
                if first[session.id] == nil {
                    first[session.id] = session
                }
                all[session.id, default: []].append(session)
            }
        }
    }

    /// The newest current task per session; on equal capture times the earlier task wins, like `max(by:)`.
    private static func latestTasks(_ current: [OrchestrationTask]) -> [SessionID: OrchestrationTask] {
        var latest: [SessionID: OrchestrationTask] = [:]
        for task in current {
            guard let sessionID = task.responsibleSession?.sessionID else { continue }
            if let existing = latest[sessionID], !(existing.snapshot.capturedAt < task.snapshot.capturedAt) {
                continue
            }
            latest[sessionID] = task
        }
        return latest
    }

    private static func currentProposals(
        _ journal: [OrchestrationDecision], tasks: [OrchestrationTask], index: SessionIndex,
        policyRevision: Int, project: String?, isRunning: (SessionID) -> Bool,
    ) -> [OrchestrationDecision] {
        var tasksByID: [OrchestrationTaskID: OrchestrationTask] = [:]
        for task in tasks where tasksByID[task.id] == nil {
            tasksByID[task.id] = task
        }
        return journal.reversed().filter { decision in
            guard decision.deliveryState == .proposed,
                  let task = tasksByID[decision.taskID],
                  task.responsibleSession == decision.target,
                  task.instructionRevision == decision.taskInstructionRevision,
                  policyRevision == decision.policyRevision,
                  let session = index.first[decision.target.sessionID], isRunning(session.id)
            else { return false }
            return project == nil || session.project == project
        }
    }
}

extension OrchestrationDashboard {
    var boardState: OrchestrationDashboardState {
        .init(
            sessions: sessions, tasks: controller.state.tasks, selected: controller.state.settings.selectedSessions,
            journal: controller.state.journal, policyRevision: controller.state.settings.policy.version,
            project: project, isRunning: isRunning, status: liveStatus,
        )
    }
}
