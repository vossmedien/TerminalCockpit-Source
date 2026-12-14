import Foundation
import VoiceConversationAPI

public extension OrchestrationController {
    /// Uses the same FIFO coordinator as typed chat, with all intervention paths disabled except,
    /// when `startsSessions`, opening a new session the user asked for. A work instruction must
    /// target an exact session via submitVoiceInstruction.
    func answerVoice(_ request: VoiceBackendRequest, startsSessions: Bool = false) async -> VoiceBackendReply {
        guard request.targetSessionID == nil else {
            return .init(request: request, status: .rejected, text: "Bitte wähle eine konkrete Zielsession.")
        }
        guard state.settings.enabled, state.settings.orchestratorAccountID != nil else {
            return .init(request: request, status: .failed, text: "Der Orchestrator ist nicht verbunden.")
        }
        guard let response = await sendChat(
            request.text, requestID: request.id, actions: startsSessions ? .startSession : .readOnly,
        ) else {
            return .init(
                request: request,
                status: .failed,
                text: "Die Anfrage wurde abgebrochen. Kein Ergebnis bestätigt.",
            )
        }
        return .init(request: request, status: response.outcome == .failed ? .failed : .answered, text: response.text)
    }
}
