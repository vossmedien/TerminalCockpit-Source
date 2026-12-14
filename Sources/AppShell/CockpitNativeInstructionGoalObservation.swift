import CoreDomain
import Foundation

extension CockpitRootView {
    /// Observes the original native state. This never repeats create_goal or claims its causal execution.
    func observeNativeGoalInstruction(_ intentID: String) async {
        let journal = NativeInstructionJournal.shared
        guard let record = try? await journal.lookup(intentID), record.receipt.needsGoalObservation,
              [.accepted, .resultSubmitted].contains(record.receipt.phase),
              let request = record.receipt.goalRequest, let sendingAt = record.receipt.sendingAt,
              sendingAt.timeIntervalSince1970.isFinite,
              sendingAt.timeIntervalSince1970 >= Double(Int64.min),
              sendingAt.timeIntervalSince1970 < Double(Int64.max),
              let session = workspaceSessions.first(where: { $0.id == record.receipt.target.sessionID }),
              Self.matchesNativeSession(record.receipt, actual: session), !session.isClaudeSession,
              let thread = session.threadID, let commands = sessionCommands else { return }
        let binding = SessionGoalBinding(session)
        let history = session.effectiveHistoryAccountID
        let before = await nativeInstructionTarget(session)
        do {
            guard let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread),
                  let createdAt = goal.createdAt, createdAt >= Int64(sendingAt.timeIntervalSince1970),
                  CockpitNativeGoalInstruction.objectiveDigest(goal.objective) == request.objectiveDigest
            else { return }
            let after = await nativeInstructionTarget(session)
            guard !Task.isCancelled, before == after, Self.matchesNativeTarget(record.receipt, actual: after),
                  workspaceSessions.contains(where: {
                      binding.matches($0) && $0.effectiveHistoryAccountID == history
                  }),
                  try await journal.lookup(intentID)?.receipt == record.receipt else { return }
            try await journal.transition(
                intentID, to: record.receipt.phase,
                detail: "Passender neuer Goalzustand beobachtet; create_goal-Beleg und Erfüllung bleiben offen.",
                goalObservation: .init(
                    objectiveDigest: request.objectiveDigest,
                    createdAt: createdAt,
                    observedAt: Date(),
                ),
            )
        } catch { /* Unavailable or changed original evidence stays unresolved, never another send. */ }
    }
}
