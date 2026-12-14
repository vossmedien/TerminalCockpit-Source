import CompanionAPI
import CoreDomain
import Foundation

struct CompanionSessionBatch {
    let lastMessages: [SessionID: String]
}

/// The session-independent inputs of one iPhone snapshot. A snapshot built in parts computes them
/// once: per part they cost task, status and message inventories five times per snapshot (1709:
/// `nativeThreadStatuses`, `nativeLastMessages` and message retention were a large share of the
/// session rows' main-thread time). Summary targets are no longer part of a row (AC-I3).
struct CompanionSessionInputs {
    let firstTasks: [SessionID: OrchestrationTask]
    let facts: CockpitSessionPresentationFacts
    let nativeStatuses: [SessionID: String]
    let approvalSessions: Set<SessionID>
    let batch: CompanionSessionBatch
}

extension CockpitRootView {
    func companionSessionInputs() -> CompanionSessionInputs {
        let tasks = (orchestration?.state.tasks ?? []).filter { !$0.isArchived }
        CockpitCompanionMessages.shared.retain(workspaceSessions)
        return CompanionSessionInputs(
            firstTasks: Dictionary(
                tasks.compactMap { task in task.responsibleSession.map { ($0.sessionID, task) } },
                uniquingKeysWith: { first, _ in first },
            ),
            facts: sessionPresentationFacts(),
            nativeStatuses: orchestration?.nativeThreadStatuses ?? [:],
            approvalSessions: Set(questionCenter.all.lazy.filter { $0.route == .openOnly }.map(\.sessionID)),
            batch: CompanionSessionBatch(lastMessages: orchestration?.nativeLastMessages ?? [:]),
        )
    }

    /// One coherent batch, including closed sessions, without rebuilding task/status inventories per row.
    func companionSessions(
        in scope: [WorkspaceSession]? = nil, inputs given: CompanionSessionInputs? = nil,
    ) -> [CompanionSessionSnapshot] {
        let sessions = scope ?? workspaceSessions
        guard !sessions.isEmpty else { return [] }
        let inputs = given ?? companionSessionInputs()
        let rows = CockpitCompanionRows.memo, now = Date()
        if scope == nil {
            rows.retain(Set(sessions.map(\.id)))
        }
        return sessions.map { session in
            let signals = inputs.facts.signals[session.id] ?? .init(activity: .idle, workUnknown: true)
            let asksApproval = inputs.nativeStatuses[session.id] == "waitingOnApproval"
                || inputs.approvalSessions.contains(session.id)
            let task = inputs.firstTasks[session.id]
            let batch = inputs.batch
            let key = companionRowKey(session, task: task, signals: signals, asksApproval: asksApproval, batch: batch)
            let reusable = { CockpitCompanionRows.linksOutlast($0, now: now) }
            return rows.row(for: session.id, key: key, now: now, reusable: reusable) {
                companionSession(session, task: task, signals: signals, asksApproval: asksApproval, batch: batch)
            }
        }
    }
}
