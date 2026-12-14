import CloudKitCompanionAdapter
import CockpitInboxFeature
import SessionFeature
import SwiftUI
import VoiceConversationAdapter
import VoiceConversationAPI
import VoiceConversationFeature

struct CockpitVoiceConversationView: View {
    let targets: [VoiceConversationTarget]
    let execute: @MainActor (VoiceBackendRequest) async -> VoiceBackendReply
    let manageCredentials: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var conversation: VoiceConversationController?

    var body: some View {
        VStack(spacing: 0) {
            if let conversation {
                CockpitVoiceOutputTestBar(conversationActive: conversation.isActive)
                    .padding([.horizontal, .top])
                CockpitVoiceModelPicker(conversationActive: conversation.isActive)
                    .padding([.horizontal, .top])
                VoiceConversationPanel(
                    controller: conversation, targets: targets,
                    credentialAvailable: { try await OpenAILiveCredential.isConfigured() },
                    manageCredentials: {
                        Task {
                            await conversation.stop()
                            manageCredentials()
                            dismiss()
                        }
                    }, dismiss: { dismiss() },
                )
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 520, idealWidth: 620, minHeight: 520, idealHeight: 700)
        .task {
            guard conversation == nil else { return }
            let synchronization = await CockpitCompanion.shared.voiceSynchronization()
            guard conversation == nil, !Task.isCancelled else { return }
            conversation = VoiceConversationController(
                transport: OpenAILiveTransport(standingInstruction: { SessionStandingInstruction.current }),
                audio: AppleVoiceDuplexAudio(),
                history: VoiceConversationHistory(defaults: .cockpit),
                synchronization: synchronization,
                backend: execute,
            )
        }
    }
}
