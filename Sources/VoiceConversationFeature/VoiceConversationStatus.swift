import SwiftUI

struct VoiceConversationStatus: View {
    let controller: VoiceConversationController
    /// Smaller once the conversation has text, so the transcript below gets the room.
    var compact = false
    @State private var holder = VoicePhaseHolder()

    private var rawPhase: VoiceConversationController.Phase {
        controller.pendingCount > 0 && !controller.isActive ? .working : controller.phase
    }

    var body: some View {
        // Re-evaluated every 100 ms so a held state is released on time without new events.
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            let phase = holder.hold.update(rawPhase, now: context.date)
            VStack(spacing: 4) {
                VoiceConversationOrb(phase: phase, level: controller.level)
                    .frame(height: compact ? 130 : 200).accessibilityHidden(true)
                Group {
                    Text(phase.title).font(.title2.weight(.semibold))
                        .accessibilityIdentifier("voice.connection-state")
                    Text(phase.explanation).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.center)
                .id(phase.title)
                .transition(.opacity)
                waitingTime(phase)
                    .padding(.top, 6)
            }
            .animation(.easeInOut(duration: 0.25), value: phase.title)
            .animation(.easeInOut(duration: 0.3), value: compact)
        }
        .frame(maxWidth: .infinity).padding(.horizontal)
        .accessibilityElement(children: .combine)
    }

    /// Always takes its row, so the window does not jump when waiting starts or ends.
    private func waitingTime(_ phase: VoiceConversationController.Phase) -> some View {
        let since = phase.isWaiting ? controller.waitingSince : nil
        return TimelineView(.periodic(from: since ?? .now, by: 1)) { context in
            let seconds = since.map { max(0, Int(context.date.timeIntervalSince($0))) } ?? 0
            Text(seconds < 12 ? "Seit \(seconds) s" : "Dauert gerade etwas länger · \(seconds) s")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .opacity(since == nil ? 0 : 1)
        .accessibilityHidden(since == nil)
    }
}

extension VoiceConversationController.Phase {
    var isWaiting: Bool {
        self == .connecting || self == .thinking || self == .working
    }

    var title: String {
        switch self {
        case .idle: "Bereit für dein Gespräch"
        case .connecting: "Wir verbinden uns …"
        case .listening: "Ich höre dir zu"
        case .thinking: "Einen Moment …"
        case .working: "Ich frage im Cockpit nach …"
        case .speaking: "Cockpit spricht"
        case .muted: "Dein Mikrofon ist stumm"
        case .closing: "Gespräch wird beendet …"
        case .failed: "Gespräch pausiert"
        }
    }

    var explanation: String {
        switch self {
        case .idle: "Starte das Gespräch oder schreibe eine Nachricht."
        case .connecting: "Die Sprachverbindung wird aufgebaut."
        case .listening: "Sprich einfach los — auch mitten in einer Antwort."
        case .thinking: "Die Antwort wird vorbereitet. Du kannst weiterreden."
        case .working: "Du kannst weiterreden oder deine Frage ergänzen."
        case .speaking: "Sprich dazwischen oder tippe auf Unterbrechen."
        case .muted: "Du hörst die Antwort weiter und kannst jederzeit schreiben."
        case .closing: "Dein Verlauf bleibt erhalten."
        case let .failed(message): message
        }
    }
}
