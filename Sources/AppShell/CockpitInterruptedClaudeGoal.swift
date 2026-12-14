import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// Which interruption of each Claude tile already went on, kept across launches: a restore and a
/// reopen of the same ended process never both send its continuation.
@MainActor
enum CockpitInterruptedGoalMemory {
    static let key = "cockpit.restore.continued-goal-interruptions"

    static func lastContinued(_ sessionID: SessionID, defaults: UserDefaults = .cockpit) -> Date? {
        let stored = defaults.dictionary(forKey: key) as? [String: Double]
        return stored?[sessionID.rawValue.uuidString].map(Date.init(timeIntervalSinceReferenceDate:))
    }

    static func record(_ sessionID: SessionID, at date: Date, defaults: UserDefaults = .cockpit) {
        var stored = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        stored[sessionID.rawValue.uuidString] = date.timeIntervalSinceReferenceDate
        defaults.set(stored, forKey: key)
    }
}

extension CockpitRootView {
    /// The open goal of a stopped Claude tile, read before its reopen starts the next process.
    func interruptedClaudeGoal(_ session: WorkspaceSession) async -> ClaudeInterruptedGoal? {
        guard session.isClaudeSession, runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true,
              let transcript = try? await readClaudeGoalTranscript(session) else { return nil }
        return ClaudeInterruptedGoal(transcript: transcript)
    }

    /// An explicit reopen starts no turn of its own; only a goal that was open when the process
    /// ended goes on, once, through the restart continuation.
    func continueReopenedClaudeGoal(_ session: WorkspaceSession, goal: ClaudeInterruptedGoal?) {
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning else { return }
        continueInterruptedClaudeWork(
            session, goal: goal, reattached: runtime.lifecycle.didReattach, turnClaimed: false, wasWorking: false,
        )
    }

    /// The restart continuation shared by restore and reopen: at most one message per interruption.
    func continueInterruptedClaudeWork(
        _ session: WorkspaceSession, goal: ClaudeInterruptedGoal?, reattached: Bool,
        turnClaimed: Bool, wasWorking: Bool,
    ) {
        // Under the launch hold only the user's own open of this tile is a release for its continuation.
        guard !recoveryDecisionGate.holdsAutomaticWork
            || CockpitResourceComposition.shared.manualStarts.contains(session.id) else { return }
        let step = ClaudeRestartContinuation.decide(
            goal: goal,
            goalHeld: CockpitClaudeGoalWaits.wait(for: session.id) != nil || CockpitManualGoalPauses.holds(session),
            isProjectLead: isProjectLeadTile(session.id), reattached: reattached,
            turnClaimed: turnClaimed, wasWorking: wasWorking,
            lastContinuedAt: CockpitInterruptedGoalMemory.lastContinued(session.id),
        )
        switch step {
        case .none:
            return
        case .continueTurn:
            CockpitOrchestrationLog.logger.notice("continuing interrupted turn in \(session.project, privacy: .public)")
            continueInterruptedClaudeTurn(session.id)
        case let .continueGoal(interrupted):
            // Recorded before sending: a crash in between must not send it a second time.
            CockpitInterruptedGoalMemory.record(session.id, at: interrupted.interruptedAt)
            _ = CockpitTurnContinuation.claim(session.id)
            // The resumed process may not carry the goal; the goal driver sets it there again.
            if CockpitClaudeGoals.goal(for: session.id) == nil, let condition = interrupted.condition {
                CockpitClaudeGoals.set(condition, for: session.id)
            }
            CockpitOrchestrationLog.logger.notice("continuing interrupted goal in \(session.project, privacy: .public)")
            sendToClaudeWhenReady(interrupted.note(), sessionID: session.id)
        }
    }
}
