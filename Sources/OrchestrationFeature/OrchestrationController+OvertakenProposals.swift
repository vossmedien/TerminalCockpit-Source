import CoreDomain
import Foundation

extension OrchestrationController {
    /// A proposal the session moved past before it went out. When a message of the orchestrator
    /// reached the session after the proposal was made (the chat relayed one in parallel), the
    /// proposal is superseded by it, not "Nicht zugestellt": CaeliCrawler got the chat's message at
    /// 08:13 on 30.09.2026 while the journal said the proposal of the same turn never arrived. Only a
    /// note of an arrival counts; an answer to the session's own request or a text held for approval
    /// reached nothing.
    func settleOvertakenProposal(at journalIndex: Int, session: SessionID?) {
        let proposedAt = state.journal[journalIndex].createdAt
        let messaged = session.map { session in
            (state.chat ?? []).contains {
                $0.role == .coordinator && $0.originSessionID == session && $0.reachedSession == true
                    && $0.outcome != .failed && $0.createdAt >= proposedAt
            }
        } ?? false
        state.journal[journalIndex].deliveryState = messaged ? .superseded : .cancelled
        state.journal[journalIndex].outcome = messaged
            ? String(
                localized: "Nicht eigens gesendet: Eine Nachricht des Orchestrators hat die Session schon erreicht.",
                bundle: .main,
            )
            : String(localized: "Nicht zugestellt: Die Session hat inzwischen weitergearbeitet.", bundle: .main)
        state.journal[journalIndex].updatedAt = Date()
    }
}
