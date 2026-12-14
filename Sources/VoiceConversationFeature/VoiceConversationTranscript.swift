import SwiftUI
import VoiceConversationAPI

/// The whole conversation, always visible below the orb. It follows new text while the reader is
/// at the end and stays put once they scroll up; the turn still being spoken is dimmed.
struct VoiceConversationTranscript: View {
    let messages: [VoiceConversationMessage]
    let liveID: UUID?
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var followsEnd = true

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if messages.isEmpty {
                    Text("Dein Gespräch erscheint hier.").foregroundStyle(.secondary)
                }
                ForEach(messages) { message in
                    bubble(message)
                }
            }
            .padding()
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 48
        } action: { _, atEnd in
            followsEnd = atEnd
        }
        .onChange(of: messages.last?.text) { _, _ in
            guard followsEnd else { return }
            withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(edge: .bottom) }
        }
    }

    private func bubble(_ message: VoiceConversationMessage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message.role == .user ? "Du" : "Cockpit").font(.caption.bold()).foregroundStyle(.secondary)
            Text(message.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                .opacity(message.id == liveID ? 0.6 : 1)
            if let spoken = message.spoken?.trimmingCharacters(in: .whitespacesAndNewlines),
               !spoken.isEmpty, spoken != message.text {
                Label(spoken, systemImage: "speaker.wave.2")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if message.interrupted {
                Text("Sprachausgabe unterbrochen").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(
            message.role == .user ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.07),
            in: RoundedRectangle(cornerRadius: 14),
        )
    }
}
