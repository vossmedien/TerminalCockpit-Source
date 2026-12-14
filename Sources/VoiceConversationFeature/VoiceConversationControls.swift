import SwiftUI

struct VoiceConversationControls: View {
    let controller: VoiceConversationController
    let hasCredential: Bool
    @State private var draft = ""
    @FocusState private var writing: Bool

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                TextField("Nachricht oder Korrektur …", text: $draft, axis: .vertical)
                    .lineLimit(1 ... 3).textFieldStyle(.roundedBorder).focused($writing)
                    .accessibilityLabel("Nachricht im selben Gespräch")
                Button("Nachricht senden", systemImage: "arrow.up.circle.fill", action: send)
                    .font(.title).labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || draft.count > 4000 || controller.phase == .closing)
                if writing {
                    Button("Tastatur schließen", systemImage: "keyboard.chevron.compact.down") { writing = false }
                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                }
            }
            if controller.isActive {
                HStack(alignment: .top, spacing: 8) {
                    control(
                        controller.isMuted ? "Mikrofon an" : "Stumm",
                        symbol: controller.isMuted ? "mic.slash.fill" : "mic.fill",
                    ) {
                        Task { await controller.setMuted(!controller.isMuted) }
                    }.disabled(controller.sessionID == nil)
                    control("Unterbrechen", symbol: "speaker.slash.fill") { controller.interruptSpeech() }
                        .disabled(controller.sessionID == nil)
                        .accessibilityLabel("Sprachantwort unterbrechen")
                    control("Beenden", symbol: "stop.fill", destructive: true) {
                        Task { await controller.stop() }
                    }
                }
                Text("Unterbrechen stoppt die Stimme. Laufende Aufträge bleiben aktiv.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            } else {
                Button {
                    writing = false
                    Task { await controller.start() }
                } label: {
                    Label(
                        controller.record.messages.isEmpty ? "Gespräch starten" : "Gespräch fortsetzen",
                        systemImage: "mic.fill",
                    )
                    .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!hasCredential || controller.phase == .closing)
            }
        }
        .padding().background(.regularMaterial)
    }

    private func send() {
        let text = draft
        draft = ""
        writing = false
        Task { await controller.sendText(text) }
    }

    private func control(
        _ title: String,
        symbol: String,
        destructive: Bool = false,
        action: @escaping () -> Void,
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.title3)
                    .frame(width: 52, height: 48)
                    .background(destructive ? Color.red.opacity(0.15) : Color.secondary.opacity(0.12), in: Capsule())
                Text(title).font(.caption).fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.center)
            }.frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain).foregroundStyle(destructive ? Color.red : Color.primary)
    }
}
