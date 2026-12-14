import CockpitInboxFeature
import SwiftUI
import VoiceConversationAdapter

/// "Ton testen": the same tone once through the conversation's voice path (A) and once plainly (B).
struct CockpitVoiceOutputTestBar: View {
    let conversationActive: Bool
    @State private var playing: VoiceOutputTest.Path?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Ton testen")
                    .font(.callout.weight(.medium))
                Button("A: Sprachpfad") { play(.voiceProcessing) }
                Button("B: normal") { play(.plain) }
            }
            .disabled(conversationActive || playing != nil)
            Text(failure ?? String(
                localized: "Welcher Ton ist zu hören? Nur während kein Gespräch läuft.",
                bundle: .main,
            ))
            .font(.caption)
            .foregroundStyle(failure == nil ? Color.secondary : Color.orange)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func play(_ path: VoiceOutputTest.Path) {
        playing = path
        failure = nil
        Task {
            do { try await VoiceOutputTest.play(path) }
            catch { failure = error.localizedDescription }
            playing = nil
        }
    }
}
