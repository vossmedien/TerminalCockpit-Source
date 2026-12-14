import CloudKitCompanionAdapter
import CompanionAPI
import SwiftUI
import VoiceConversationAdapter
import VoiceConversationAPI
import VoiceConversationFeature

struct LiveVoiceModeView: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionCommands.self) private var commands
    @Environment(\.dismiss) private var dismiss
    @State private var conversation: VoiceConversationController?

    var body: some View {
        Group {
            if let conversation {
                VoiceConversationPanel(
                    controller: conversation, targets: sync.sortedSessions.filter(\.isRunning).map {
                        .init(id: $0.sessionID, name: "\($0.project) · \($0.title)")
                    }, credentialAvailable: { try await OpenAILiveCredential.isConfigured() },
                    saveCredential: { try await OpenAILiveCredential.save($0) }, dismiss: { dismiss() },
                )
            } else {
                ProgressView()
            }
        }
        .task {
            guard conversation == nil else { return }
            conversation = VoiceConversationController(
                transport: OpenAILiveTransport(), audio: AppleVoiceDuplexAudio(),
                history: VoiceConversationHistory(defaults: CompanionAppGroup.defaults),
                synchronization: CompanionSecureEnvironment.voiceSynchronization(),
                backend: CompanionVoiceBackend(sync: sync, commands: commands).execute,
            )
        }
    }
}
