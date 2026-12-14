import SwiftUI
import VoiceConversationFeature

/// Legacy voice mode uses the same sphere as the live conversation on Mac and iPhone.
struct VoiceOrb: View {
    let phase: VoiceConversation.Phase
    let level: Float

    var body: some View {
        VoiceConversationOrb(phase: livePhase, level: level)
    }

    private var livePhase: VoiceConversationController.Phase {
        switch phase {
        case .idle: .idle
        case .listening: .listening
        case .thinking: .thinking
        case .speaking: .speaking
        case let .failed(message): .failed(message)
        }
    }
}
