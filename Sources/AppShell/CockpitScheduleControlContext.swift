import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import CryptoKit
import Foundation
import ProjectFeature

extension CockpitRootView {
    func scheduleControlSessionContext(_ request: ScheduleControlRequest, sessionID: UUID) async throws
        -> (ScheduledSessionContext, String) {
        try await requireCurrentScheduleCoordinator(request)
        guard let session = revivedSession(where: { $0.id.rawValue == sessionID }) else {
            throw ScheduleControlError.denied
        }
        func authorize() throws {
            let (source, lead, orchestrator) = try scheduleControlSource(request, mutation: false)
            try requireScheduleControlTarget(
                .session(scheduleContextTarget(session)), context: nil, source: source,
                lead: lead, orchestrator: orchestrator, mutation: false,
            )
        }
        try authorize()
        let result = try await observedScheduleContext(session)
        try await requireCurrentScheduleCoordinator(request)
        try authorize()
        return result
    }

    /// Uses the same fresh native observation as the product Goal controls; never writes a Goal.
    private func observedScheduleContext(_ session: WorkspaceSession) async throws
        -> (ScheduledSessionContext, String) {
        let binding = SessionGoalBinding(session)
        let goal: SessionGoalSnapshot
        do { goal = try await readSessionGoal(session) }
        catch { throw ScheduleControlError.unavailable }
        guard allWorkspaceSessions.contains(where: { binding.matches($0) }) else { throw ScheduleControlError.denied }
        return try (
            Self.scheduleContext(session, target: scheduleContextTarget(session), goal: goal),
            goal.state.rawValue,
        )
    }

    private func scheduleContextTarget(_ session: WorkspaceSession) -> ScheduledSessionTarget {
        .init(
            sessionID: session.id, projectID: session.projectID, accountID: session.accountID,
            provider: automationProvider(for: session.accountID), threadID: session.threadID,
        )
    }

    static func scheduleContext(_ session: WorkspaceSession, target: ScheduledSessionTarget, goal: SessionGoalSnapshot)
        throws -> ScheduledSessionContext {
        guard ![.unknown, .pausePending].contains(goal.state),
              goal.state == .absent ? goal.objective == nil : goal.objective != nil,
              target.provider == "claude" || goal.state == .absent || goal.native?.createdAt != nil
        else { throw ScheduleControlError.unavailable }
        let digest = goal.objective.map {
            SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let context = ScheduledSessionContext(
            target: target, workingDirectory: session.path, goalCreatedAt: goal.native?.createdAt,
            goalObjectiveSHA256: digest, goalTokenBudget: goal.native?.tokenBudget,
        )
        try context.validate()
        return context
    }

    /// Rechecked at admission and at the existing scheduler/native-input effect boundaries.
    func requireScheduledSessionContext(
        _ action: ScheduledAction, mandatory: Bool = false, executable: Bool = false,
    ) async throws {
        guard case .session = action.target else { return }
        guard let expected = action.sessionContext else {
            if mandatory {
                throw ScheduleControlError.denied
            }
            return
        }
        guard let session = workspaceSessions.first(where: { $0.id == expected.target.sessionID }),
              scheduleContextTarget(session) == expected.target, session.path == expected.workingDirectory else {
            throw ScheduleControlError.denied
        }
        let (observed, state) = try await observedScheduleContext(session)
        // Target and CWD were matched above, so a difference here is the Goal alone; name it at the
        // run boundaries instead of the generic binding refusal (7C1E2A40, 20.10.2026).
        guard observed == expected else {
            throw executable ? ScheduledGoalBindingChanged() : ScheduleControlError.denied
        }
        // A goal wait reads as paused with its kept goal; the Cockpit's own pause yields to this run,
        // otherwise the run waits for the goal and the goal for the run (review of integration 1616).
        let yields = state == "paused" && CockpitClaudeGoalWaits.wait(for: session.id)
            .map { $0.yieldsToSchedule && $0.matches(session) } == true
        if executable, !yields,
           ["paused", "pausePending", "usageLimited", "budgetLimited", "blocked", "complete"].contains(state) {
            throw ScheduleControlError.unavailable
        }
    }
}

/// The session's Goal was cleared or replaced after the plan bound it; the run never wakes the session.
struct ScheduledGoalBindingChanged: Error {}
