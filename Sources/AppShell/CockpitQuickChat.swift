import DesignSystem
import OrchestrationFeature
import SwiftUI
import VoiceConversationAPI
import VoiceConversationFeature

/// The same coordinator chat is available without leaving a focused session, the grid or Canvas.
struct CockpitQuickChat: View {
    @Environment(\.dismiss) private var dismiss
    let controller: OrchestrationController
    let resume: () async -> Void
    let dictation: OrchestratorDictation
    let openFullOrchestration: () -> Void
    let voiceTargets: [VoiceConversationTarget]
    let executeVoice: @MainActor (VoiceBackendRequest) async -> VoiceBackendReply

    var body: some View {
        NavigationStack {
            OrchestrationChatView(
                controller: controller,
                resume: resume,
                dictation: dictation,
                hide: { dismiss() },
                voiceTargets: voiceTargets,
                executeVoice: executeVoice,
            )
            .navigationTitle(String(localized: "Schnellchat", bundle: .main))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Schließen", bundle: .main)) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(String(localized: "Orchestrierung öffnen", bundle: .main)) {
                        openFullOrchestration()
                    }
                }
            }
        }
        .frame(minWidth: 420, minHeight: 560)
    }
}

extension CockpitRootView {
    @ViewBuilder
    var quickChatSheet: some View {
        if let orchestration {
            CockpitQuickChat(
                controller: orchestration,
                resume: resumeOrchestration,
                dictation: OrchestratorDictation(
                    controller: voiceInputController, start: startOrchestratorDictation,
                ),
                openFullOrchestration: {
                    showsQuickChat = false
                    showsOrchestrationDashboard = true
                },
                voiceTargets: workspaceSessions.filter {
                    runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
                }.map {
                    .init(id: $0.id.rawValue, name: "\($0.project) · \($0.session)")
                },
                executeVoice: { await executeVoice($0) },
            )
        }
    }
}

extension CockpitRootView {
    var presentedContent: some View {
        sessionPresentations
            .cockpitSheet(isPresented: $showsBulkRuntimeSwitch, onDismiss: resetBulkRuntimeSwitch) {
                bulkRuntimeSwitchSheet
            }
            .cockpitSheet(isPresented: $showsQuickChat, onDismiss: accountsParentDidDismiss) { quickChatSheet }
    }
}
