import AppleMailAdapter
import CoreDomain
import Foundation
import MailboxFeature
import OrchestrationFeature

extension CockpitRootView {
    func performLocalOrchestratorSetting(_ action: OrchestratorAction, context: ActionContext) throws -> String {
        guard action.kind == .setJev else {
            throw NativeControlError("Mails lesen ist nur im direkten Orchestrator-Chat verfügbar.")
        }
        return try changeJev(action, context: context)
    }

    func readMailForCoordinator(_ mail: OrchestratorMailRequest) async throws -> String {
        let query = try OrchestratorMailQuery(
            account: mail.account, mailbox: mail.mailbox, sender: mail.sender, subject: mail.subject,
            receivedAfter: mail.receivedAfter, receivedBefore: mail.receivedBefore, limit: mail.limit,
        )
        // The mails' text is foreign; the coordinator reads it as data (`CockpitRelayFence`).
        let found = try await AppleMailReader().readForOrchestrator(query)
        let room = OrchestrationChatMessage.maximumTextLength - CockpitRelayFence.shortRule.count - 1
        return CockpitRelayFence.shortRule + "\n" + CockpitRelayFence.wrap(found, source: .mail, maxCharacters: room)
    }
}
