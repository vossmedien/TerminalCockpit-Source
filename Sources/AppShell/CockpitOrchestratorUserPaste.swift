import CoreDomain
import Foundation

extension WorkspaceSessionRuntime {
    /// Returns nil for ordinary typing, allowing the existing screen/keystroke boundary to run.
    func routePastedOrchestratorMention(
        screen: String, typed: String, handler: (SessionID, SessionOrchestratorMention) -> Void,
    ) -> Bool? {
        guard lifecycle.userInputProvenance?.containsManualPaste == true,
              SessionOrchestratorMention.split(typed) != nil else { return nil }
        if var mention = SessionOrchestratorMention.resolveCapturedPaste(
            screen: screen, typed: typed, provenance: lifecycle.userInputProvenance,
        ), mention.sessionPart.isEmpty, lifecycle.performInputEdit(.clearInput) {
            mention.markInputCleared()
            handler(sessionID, mention)
            return true
        }
        // A small visible paste can still use the existing exact-tail path. A collapsed paste
        // with unknown earlier text must not erase a character count guessed from its payload.
        if let visible = SessionOrchestratorMention.resolve(screen: screen, typed: typed),
           visible.typedByUser, SessionOrchestratorMention.parse(screen: screen) != nil {
            return nil
        }
        CockpitOrchestratorMentions.rejectionHandler?(String(localized:
            "Die eingefügte Anfrage konnte nicht sicher aus der Eingabe übernommen werden. Sie bleibt dort stehen."))
        return true
    }
}
