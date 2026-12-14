import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    func recordExternalNoteWait(
        _ receipt: OrchestratorMessageReceipt, reason: String, store: OrchestratorMessageInbox,
    ) async {
        _ = await Task.detached(priority: .utility) {
            try? store.recordWait(id: receipt.request.id, expected: receipt.phase, reason: reason)
        }.value
    }

    func finishExternalNote(
        _ receipt: OrchestratorMessageReceipt, phase: OrchestratorMessagePhase,
        nativeTurnID: String? = nil, error: String? = nil, store: OrchestratorMessageInbox,
    ) async -> OrchestratorMessageReceipt? {
        await Task.detached(priority: .utility) {
            try? store.transition(
                id: receipt.request.id, expected: receipt.phase, to: phase, nativeChatID: nativeTurnID, error: error,
            )
        }.value
    }
}
