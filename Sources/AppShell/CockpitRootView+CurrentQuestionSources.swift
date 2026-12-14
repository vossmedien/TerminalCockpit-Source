import CoreDomain
import OrchestrationFeature

extension CockpitRootView {
    /// A stored question is actionable only in the live conversation that raised it. A new tile
    /// in the same project, or an account/thread switch on the old tile, is a different source.
    func isCurrentRaisedQuestion(_ question: OrchestrationUserQuestion) -> Bool {
        guard let orchestration,
              let session = workspaceSessions.first(where: { $0.id == question.sessionID }),
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
              let task = orchestration.state.tasks.first(where: { $0.id == question.taskID && !$0.isArchived }),
              let source = task.responsibleSession, OrchestrationCurrentSession.matches(source, session)
        else { return false }
        guard question.isReply else { return true }
        guard let decisionID = orchestration.questionDecisionID(for: task.id),
              let decision = orchestration.state.journal.first(where: { $0.id == decisionID })
        else { return false }
        return decision.target == source && decision.taskInstructionRevision == task.instructionRevision
    }

    func isLiveQuestionSession(_ sessionID: SessionID) -> Bool {
        guard runtimeStore.runtime(for: sessionID)?.lifecycle.isRunning == true else { return false }
        // A plain loop: a closure in main-actor code pays an executor check per element, here per
        // session for every question source (1711 sample: ~8 ms/s).
        for session in workspaceSessions where session.id == sessionID {
            return !scopeStopped(session)
        }
        return false
    }
}
