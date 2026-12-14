import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// When a goal resume for a session was last attempted: a failing one (e.g. the terminal not yet
/// reattached after a start) is retried after a pause, not on every queue pass and not never.
@MainActor
enum CockpitWorkerReportGoalResumes {
    static var attempted: [SessionID: Date] = [:]
    static let retryInterval: TimeInterval = 60
    /// Reports to a lead that a paused goal must not hold back: own and external delegations'.
    static let reportScopes: Set<String> = ["worker-report", ExternalReportLeadNotice.scope]
}

extension CockpitRootView {
    /// The Cockpit pauses a Claude goal that only kept saying it waits and asks the user on a card.
    /// Reports and notes never type over an open question, so a worker report for such a lead waited
    /// behind that card for good, while the lead waited for exactly such news. When the automatic card
    /// is the session's only open question, the goal resumes as with "Ziel fortsetzen"; the card goes
    /// and the report follows through its unchanged fences. Any other question keeps the report back.
    func resumeGoalWaitsForWorkerReports() {
        let reports = NativeInstructionJournal.shared.waitingRecords().filter {
            $0.receipt.authorizationScope.map(CockpitWorkerReportGoalResumes.reportScopes.contains) == true
        }
        for id in Set(reports.map(\.receipt.target.sessionID)) {
            guard let session = workspaceSessions.first(where: { $0.id == id }), session.isClaudeSession,
                  reports.contains(where: { Self.matchesNativeSession($0.receipt, actual: session) }),
                  let wait = CockpitClaudeGoalWaits.wait(for: id),
                  Self.onlyAutomaticGoalWait(wait, session: session, questions: questionCenter.all),
                  !questionCenter.isDelivering(to: id),
                  runtimeStore.runtime(for: id)?.lifecycle.isRunning == true,
                  Date().timeIntervalSince(CockpitWorkerReportGoalResumes.attempted[id] ?? .distantPast)
                  >= CockpitWorkerReportGoalResumes.retryInterval
            else { continue }
            CockpitWorkerReportGoalResumes.attempted[id] = Date()
            Task {
                let outcome: String
                do {
                    let transcript = try await readClaudeGoalTranscript(session)
                    if Self.goalWaitIsSuperseded(
                        wait, transcript: transcript, storedGoal: CockpitClaudeGoals.goal(for: id),
                    ) {
                        // The lead runs another goal now: the pause and its card are over, nothing is typed.
                        guard CockpitClaudeGoalWaits.wait(for: id) == wait else { return }
                        CockpitClaudeGoalWaits.set(nil, for: id)
                        outcome = "goal wait superseded by a newer goal; its card is removed for a worker report"
                    } else if transcript.isUsageLimited {
                        outcome = "goal stays paused; usage limit holds the lead"
                    } else {
                        try await resumeBoundClaudeGoal(wait, in: session)
                        outcome = "goal resumed for a waiting worker report"
                    }
                } catch {
                    outcome = "goal stays paused, retried later: \(error)"
                }
                CockpitOrchestrationLog.logger.notice(
                    "\(outcome, privacy: .public) session=\(id.rawValue.uuidString, privacy: .public)",
                )
            }
        }
    }

    /// The pause took this goal away; another goal set since (by the Cockpit or in the tile) ends it.
    /// An active goal whose wording the read part does not hold proves nothing and keeps the pause.
    static func goalWaitIsSuperseded(
        _ wait: ClaudeGoalWait,
        transcript: ClaudeTranscript,
        storedGoal: String?,
    ) -> Bool {
        if let storedGoal, storedGoal != wait.goal {
            return true
        }
        guard transcript.hasActiveGoal, let condition = transcript.goalCondition else { return false }
        return condition != wait.goal
    }

    /// The session's only open question is the Cockpit's own automatic goal-wait card.
    static func onlyAutomaticGoalWait(
        _ wait: ClaudeGoalWait, session: WorkspaceSession, questions: [CockpitQuestion],
    ) -> Bool {
        !wait.isManual && wait.matches(session)
            && questions.allSatisfy { $0.sessionID != session.id || $0.route == .goalWait }
    }
}
