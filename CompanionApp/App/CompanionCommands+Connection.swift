import CompanionAPI
import Foundation
import VoiceConversationAPI

enum CompanionCommandSendOutcome {
    case sent(UUID)
    case knownUnsent
    case uncertain
}

extension CompanionCommands {
    /// A stale heartbeat may only mean that iOS deferred its background refresh. Read the bound
    /// CloudKit state once before admitting an interactive command, and never claim Mac execution.
    func prepareConnectionForSend() async -> Bool {
        guard await sync.refreshConnectionIfNeeded() else {
            recordSendError(sync.lastError ?? String(
                localized: "Der Mac-Status konnte nicht aktualisiert werden. Es wurde kein Auftrag gesendet.",
            ))
            return false
        }
        return true
    }

    /// Returns the stable request ID used to read only this turn's reply.
    @discardableResult
    func sendVoice(_ request: VoiceBackendRequest) async -> UUID? {
        guard await prepareConnectionForSend() else { return nil }
        guard let item = try? CompanionEnvelope.encode(CompanionVoiceRequest(request: request)) else { return nil }
        do {
            try await sync.transport.save([item])
            recordSendError(nil)
            return request.id
        } catch {
            recordSendError(error.localizedDescription)
            // The direct lane may have delivered it: wait for that reply instead of asking again.
            return wentAhead(item) ? request.id : nil
        }
    }
}
