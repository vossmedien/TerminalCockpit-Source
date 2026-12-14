import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CodexCLIOrchestrationWorkers {
    static func applyCompletedTurnEvidence(
        _ observed: CodexCLIObservation, work: CodexNativeWorkSnapshot?, completed: (last: String, previous: String?)?,
        to result: inout OrchestrationRuntimeSnapshot,
    ) {
        (result.latestCompletedTurnID, result.previousTurnID) = (completed?.last, completed?.previous)
        guard let proof = work?.completedTurnWithoutProgress, proof.turnID == completed?.last,
              proof.previousTurnID == observed.waiting?.previousEndedTurnID,
              work?.goalWasRead == true, work?.goal == proof.goal, observed.goal == proof.goal,
              let message = observed.history.visibleHistory.last, message.role == .assistant,
              message.id == proof.messageID else { return }
        result.lastCompletedTurnID = proof.turnID
    }

    struct UserTurn {
        let at: Date
        let messagesBefore: Int
    }

    static func userTurn(
        _ observed: CodexCLIObservation, session: SessionID,
        automatic: OrchestrationAutomaticInputs = .shared,
    ) -> UserTurn? {
        let inputs = (observed.waiting?.recentUserInputs ?? []).map {
            OrchestrationUserTurn.Input(text: $0.text, at: $0.date)
        }
        guard let index = OrchestrationUserTurn.newestOwn(inputs, session: session, automatic: automatic),
              let text = inputs[index].text else { return nil }
        let history = observed.history.visibleHistory
        let boundary = history.lastIndex { message in
            guard message.role == .user else { return false }
            if message.text == text {
                return true
            }
            // A bounded history may clip this native input. Its original timestamp is unchanged.
            return message.text.hasSuffix("…") && text.hasPrefix(message.text.dropLast())
        } ?? 0
        return .init(at: inputs[index].at, messagesBefore: boundary)
    }
}
