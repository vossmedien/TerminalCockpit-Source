import CoreDomain
import Foundation
import VoiceInputFeature

extension VoiceInputController {
    struct PendingDelivery: Equatable, Identifiable {
        let id = UUID()
        let sessionID: SessionID
        let transcript: String
        let action: DeliveryAction
        let recognitionEngine: VoiceInputRecognitionEngine
        let fallbackMessage: String?

        init(
            sessionID: SessionID,
            transcript: String,
            action: DeliveryAction,
            recognitionEngine: VoiceInputRecognitionEngine = .appleSpeech,
            fallbackMessage: String? = nil,
        ) {
            self.sessionID = sessionID
            self.transcript = transcript
            self.action = action
            self.recognitionEngine = recognitionEngine
            self.fallbackMessage = fallbackMessage
        }
    }
}
