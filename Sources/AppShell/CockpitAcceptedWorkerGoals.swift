import CoreDomain
import Foundation

/// A Claude worker whose result its lead accepted has nothing left to do, yet its handed-over goal
/// stays active and starts turn after turn (24.10.2026: "dadurch drehen sich Sessions ewig im Kreis").
/// The goal ends once per delegation and objective; history and tile stay, closing follows as before.
@MainActor
enum CockpitAcceptedWorkerGoals {
    static var ended: Set<String> = []
    static var failedEnds: [String: Date] = [:]
    static let retryAfter: TimeInterval = 10 * 60
    static let reason = "vom Lead abgenommen"

    /// Only the goal it was handed and only without a user turn since the report: a goal or an
    /// instruction the user gave the finished tile afterwards keeps it going.
    static func endsGoal(
        _ link: WorkerLink, accepted: Bool, goal: SessionGoalSnapshot?, lastUserInput: Date?,
    ) -> Bool {
        guard link.reported, link.outcome == .success, accepted, goal?.state == .active,
              let objective = goal?.objective, let handed = link.handoff?.goal,
              CockpitSessionInputs.sameGoal(objective, handed) else { return false }
        return CockpitFinishedWorkerClosure.inputPrecedesReport(link, lastInput: lastUserInput)
    }

    /// Externally-delegated workers have no `WorkerLink`, yet their delegation receipt records acceptance
    /// and handed-over goal: clear that goal cleanly before the unfulfillable-goal watchdog asks anyone.
    static func endsAcceptedReceiptGoal(
        accepted: Bool, handedGoal: String?, reportedAt: Date, goal: SessionGoalSnapshot?, lastUserInput: Date?,
    ) -> Bool {
        guard accepted, goal?.state == .active, let objective = goal?.objective,
              let handedGoal, CockpitSessionInputs.sameGoal(objective, handedGoal) else { return false }
        return lastUserInput.map { $0 <= reportedAt } ?? true
    }

    static func key(_ delegationID: String, objective: String) -> String {
        delegationID + "|" + objective
    }

    static func key(_ link: WorkerLink, objective: String) -> String {
        key(link.delegationID, objective: objective)
    }
}

extension CockpitRootView {
    func endAcceptedWorkerGoals(now: Date = Date()) async {
        for session in workspaceSessions where session.isClaudeSession {
            guard CockpitWorkerLinks.shared.queuedInputs[session.id]?.isEmpty != false,
                  runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
                  let goal = ClaudeActivityMonitor.shared.goalObservation(for: session),
                  goal.state == .active, let objective = goal.objective,
                  let delegationID = await acceptedDelegationIDToEnd(for: session, goal: goal) else { continue }
            let key = CockpitAcceptedWorkerGoals.key(delegationID, objective: objective)
            guard !CockpitAcceptedWorkerGoals.ended.contains(key),
                  now.timeIntervalSince(CockpitAcceptedWorkerGoals.failedEnds[key] ?? .distantPast)
                  >= CockpitAcceptedWorkerGoals.retryAfter else { continue }
            do {
                // Its goal starts every turn anew; only an interrupt ever finds it between turns.
                _ = try await endSessionGoal(
                    session, reason: CockpitAcceptedWorkerGoals.reason, expectedObjective: objective,
                    interruptsTurn: true,
                )
                CockpitAcceptedWorkerGoals.ended.insert(key)
                CockpitAcceptedWorkerGoals.failedEnds[key] = nil
                CockpitOrchestrationLog.logger.notice(
                    "ended accepted worker goal \(delegationID, privacy: .public)",
                )
            } catch {
                CockpitAcceptedWorkerGoals.failedEnds[key] = now
                CockpitWorkerRetention.note(delegationID, "Goal-Ende unbestätigt: \(error.localizedDescription)")
            }
        }
    }

    private func acceptedDelegationIDToEnd(
        for session: WorkspaceSession, goal: SessionGoalSnapshot,
    ) async -> String? {
        // Any input since the report, also the lead's, may have started the running turn: it stays.
        let lastUserInput = [
            sessionInputAt(session.id), ClaudeActivityMonitor.shared.userTurns[session.id],
            CockpitWorkerLinks.shared.lastInputAt[session.id],
        ].compactMap(\.self).max()
        if let link = CockpitWorkerLinks.shared.links[session.id] {
            let accepted = link.accepted == true
                || CockpitFinishedWorkerClosure.acceptedPresentation(session)?.delegationID == link.delegationID
            return CockpitAcceptedWorkerGoals.endsGoal(
                link, accepted: accepted, goal: goal, lastUserInput: lastUserInput,
            ) ? link.delegationID : nil
        }
        guard let reported = await reportedDelegation(for: session) else { return nil }
        let accepted = reported.accepted
            || CockpitFinishedWorkerClosure.acceptedPresentation(session)?.delegationID == reported.id
        return CockpitAcceptedWorkerGoals.endsAcceptedReceiptGoal(
            accepted: accepted, handedGoal: reported.goal, reportedAt: reported.reportedAt,
            goal: goal, lastUserInput: lastUserInput,
        ) ? reported.id : nil
    }

    /// Explicit requester tile, else the project's live lead so externally-delegated workers do not
    /// escalate an already-reported goal pause to the user as an inbox card.
    func unfulfillableGoalLead(
        for session: WorkspaceSession, reported: CockpitUnfulfillableGoals.ReportedDelegation?,
    ) -> SessionID? {
        let explicit = reported?.lead ?? CockpitWorkerLinks.shared.links[session.id]?.parent
        if let explicit, workspaceSessions.contains(where: { $0.id == explicit }) {
            return explicit
        }
        guard let lead = orchestration?.projectLead(for: session.projectID).flatMap(projectLeadSession)?.id,
              lead != session.id else { return nil }
        return lead
    }
}
