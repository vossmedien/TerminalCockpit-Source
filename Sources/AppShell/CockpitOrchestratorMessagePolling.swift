import CockpitInboxFeature
import Foundation
import ProjectFeature

extension CockpitRootView {
    /// Returns true while a receipt the message cycle drives (queued, sending, unknown) is open.
    @discardableResult
    func pollOrchestratorMessageReceipts() async -> Bool {
        guard isPrimaryWindow, didBootstrapWorkspace, !recoveryDecisionGate.holdsAutomaticWork,
              !CockpitRunningSessionMemory.isTerminating else { return true }
        guard !CockpitQuestionLoop.inFlight.contains("orchestrator-messages")
            || !CockpitQuestionLoop.inFlight.contains("external-session-notes") else { return true }
        let store = OrchestratorMessageInbox(inbox: .standard)
        let receipts = await Task.detached(priority: .utility) { try? store.receipts() }.value ?? []
        CockpitQuestionLoop.runDetached("orchestrator-messages") {
            await runOrchestratorMessageCycle(receipts: receipts)
        }
        CockpitQuestionLoop.runDetached("external-session-notes") {
            await runOrchestratorMessageCycle(receipts: receipts, externalNotes: true)
        }
        return receipts.contains { [.queued, .sending, .unknown].contains($0.phase) }
    }
}
