import CompanionAPI
import Foundation
import VoiceConversationAPI

/// The phone submits once and correlates the Mac reply independently of the audio connection.
@MainActor
struct CompanionVoiceBackend {
    let sync: CompanionSync
    let commands: CompanionCommands

    func execute(_ request: VoiceBackendRequest) async -> VoiceBackendReply {
        await sync.refresh()
        guard sync.isMacOnline() else {
            return .init(
                request: request,
                status: .rejected,
                text: "Der Mac ist nicht erreichbar. Es wurde kein Auftrag gesendet.",
            )
        }
        if let reason = CompanionVoiceRequest(request: request).rejection(level: sync.heartbeat?.accessLevel ?? .off) {
            return .init(request: request, status: .rejected, text: reason)
        }
        guard await commands.sendVoice(request) != nil else {
            return .init(
                request: request,
                status: .failed,
                text: "Der Auftrag konnte nicht bestätigt werden. Vor erneutem Senden den Sessionstand prüfen.",
            )
        }
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline, !Task.isCancelled {
            await sync.refresh()
            if let reply = commands.voiceReply(for: request) {
                return reply
            }
            try? await Task.sleep(for: .seconds(1))
        }
        return .init(
            request: request,
            status: .failed,
            text: "Der Mac hat noch kein Ergebnis bestätigt. Der Auftrag wird nicht erneut gesendet.",
        )
    }
}
