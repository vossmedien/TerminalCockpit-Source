import CoreDomain
import Foundation

extension OrchestrationController {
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
