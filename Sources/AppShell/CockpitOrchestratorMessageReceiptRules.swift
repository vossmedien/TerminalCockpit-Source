import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    static func mayConcludeMissingOrchestratorReply(
        _ receipt: OrchestratorMessageReceipt, deliveryIsActive: Bool,
    ) -> Bool {
        receipt.phase == .sending && !deliveryIsActive
    }

    /// The provenance a reply to this request carries: information stays marked as agent
    /// information, a user-authorized task is an ordinary coordinator turn.
    static func orchestratorReplyProvenance(
        _ request: OrchestratorMessageRequest,
    ) -> OrchestrationChatMessage.Provenance? {
        request.kind == .userTask ? nil : .externalAgentInformation
    }

    static func orchestratorReplyThread(
        _ answer: OrchestrationChatMessage?, account: AccountID, requestThread: String, requestID: UUID,
        provenance: OrchestrationChatMessage.Provenance? = .externalAgentInformation,
    ) -> String? {
        guard let answer else { return requestThread }
        guard answer.role == .coordinator, answer.inReplyTo == requestID,
              answer.provenance == provenance else { return nil }
        guard let binding = answer.nativeReplyBinding else { return requestThread }
        guard binding.accountID == account, binding.requestThreadID == requestThread else { return nil }
        return binding.threadID
    }

    /// A reply observed after a coordinator restart may name its replacement thread. Accept that
    /// rotation only when native provenance proves both the originally claimed target and the
    /// currently selected coordinator; legacy replies remain bound to the claimed thread.
    static func reconciledOrchestratorReplyTarget(
        _ answer: OrchestrationChatMessage, receipt: OrchestratorMessageReceipt,
        currentAccount: AccountID?, currentThread: String?, requestID: UUID,
    ) -> (account: AccountID, thread: String)? {
        guard let rawAccountID = receipt.targetAccountID,
              let accountUUID = UUID(uuidString: rawAccountID),
              let requestThread = receipt.targetThreadID else { return nil }
        let account = AccountID(rawValue: accountUUID)
        guard currentAccount == account,
              let replyThread = orchestratorReplyThread(
                  answer, account: account, requestThread: requestThread, requestID: requestID,
                  provenance: orchestratorReplyProvenance(receipt.request),
              ),
              currentThread == replyThread else { return nil }
        return (account, replyThread)
    }

    static func preDispatchRejectionMatchesClaimedTarget(
        _ answer: OrchestrationChatMessage, account: AccountID, requestThread: String, requestID: UUID,
    ) -> Bool {
        guard answer.preDispatchRejected == true, answer.outcome == .failed,
              let binding = answer.nativeReplyBinding else { return false }
        return answer.role == .coordinator && answer.inReplyTo == requestID
            && binding.accountID == account && binding.requestThreadID == requestThread
            && binding.threadID == requestThread
    }

    /// A missing reply is uncertain even when the coordinator later changes.
    static func orchestratorReplyFailure(
        answer: OrchestrationChatMessage?, sourceIsValid: Bool,
    ) -> String? {
        guard sourceIsValid else { return "TARGET_CHANGED" }
        return answer == nil ? "NATIVE_REPLY_UNCONFIRMED" : nil
    }

    static func orchestratorAgentMessage(_ request: OrchestratorMessageRequest) -> String {
        request.formattedMessage
    }
}
