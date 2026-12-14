import CodexAppServerClient
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    func applyNativeQuestionEvidence(
        to snapshot: inout OrchestrationRuntimeSnapshot,
        client: CodexAppServerClient, loaded: LoadedOrchestrationSnapshot,
    ) async {
        snapshot.questionOccurrenceID = await nativeQuestionOccurrenceID(client: client, snapshot: loaded)
        snapshot.resolvedQuestionOccurrenceIDs = await client
            .resolvedQuestionOccurrenceIDs(threadID: loaded.thread.id)
    }

    func nativeQuestionOccurrenceID(
        client: CodexAppServerClient, snapshot: LoadedOrchestrationSnapshot,
    ) async -> String? {
        guard let turnID = snapshot.activeTurnID else { return nil }
        let kind: AppServerPendingQuestion.Kind
        switch snapshot.status {
        case "waitingOnUserInput": kind = .input
        case "waitingOnApproval": kind = .approval
        default: return nil
        }
        return await client.pendingQuestion(
            threadID: snapshot.thread.id, turnID: turnID, kind: kind,
        )?.occurrenceID
    }
}
