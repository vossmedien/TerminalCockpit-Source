import DesignSystem
import OrchestrationFeature
import SwiftUI

/// What the Agents page steers from its header while the chat itself shows no head: the channel, the
/// search row, the voice sheet and the clearing dialog.
@MainActor
@Observable
final class OrchestrationChatChrome {
    var showsInternal = false
    var showsSearch = false
    var showsVoiceConversation = false
    var confirmsClearing = false
}

/// The composer's other recipient: the session whose question the page shows above it.
struct OrchestrationChatRedirect {
    let recipient: String
    let draft: Binding<String>
    let send: (String) -> Void
    /// Gives the composer back to the orchestrator, for a reply to one of its messages.
    let cancel: () -> Void
}

/// The chat's own head and channel switch, as the quick chat (⌥⌘K) shows them. The Agents page hides
/// both: its header names the orchestrator once and holds the same actions in its menu.
extension OrchestrationChatView {
    var header: some View {
        HStack(spacing: CockpitSpacing.small) {
            OrchestrationChatAvatar(role: .coordinator)
            VStack(alignment: .leading, spacing: 1) {
                Text(String(localized: "Orchestrator", bundle: .main)).font(.headline)
                Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if controller.isWaitingToAnswerChat || controller.isAnsweringChat {
                Button(String(localized: "Alle abbrechen", bundle: .main), systemImage: "xmark") {
                    Task { await controller.cancelChat() }
                }
                .help(String(localized: "Wartende und laufende Anfragen beider Chatansichten abbrechen", bundle: .main))
            }
            if executeVoice != nil {
                Button("Gespräch starten", systemImage: "waveform") { ui.showsVoiceConversation = true }
                    .labelStyle(.iconOnly).help("Gespräch mit dem Cockpit starten")
            }
            Menu {
                Button(String(localized: "Gesamten Verlauf leeren …", bundle: .main), systemImage: "trash") {
                    ui.confirmsClearing = true
                }
                .disabled(controller.chatMessages.isEmpty)
                if let hide {
                    Divider()
                    Button(
                        String(localized: "Chat ausblenden", bundle: .main),
                        systemImage: "sidebar.trailing",
                        action: hide,
                    )
                }
            } label: {
                Label(String(localized: "Chat-Optionen", bundle: .main), systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(String(localized: "Chat-Optionen", bundle: .main))
        }
        .padding(.horizontal, CockpitSpacing.large).padding(.vertical, CockpitSpacing.medium)
    }

    var channelPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Chatansicht", selection: Binding(get: { showsInternal }, set: { showsInternal = $0 })) {
                Text("Dein Chat").tag(false)
                Text("Interne Kommunikation").tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("orchestrator.chat.channel")
            Text("Gemeinsamer Kontext · getrennte Ansichten")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, CockpitSpacing.large).padding(.bottom, 10)
    }

    private var statusText: String {
        if isAnswering {
            return timedStatus(String(localized: "Antwortet", bundle: .main))
        }
        if controller.hasPendingChat(provenance: showsInternal ? .externalAgentInformation : nil) {
            return String(localized: "Wartet auf laufende Bewertung", bundle: .main)
        }
        return controller.isPaused
            ? String(localized: "Pausiert · Chat ist verfügbar", bundle: .main)
            : String(localized: "Bereit", bundle: .main)
    }

    private func timedStatus(_ text: String) -> String {
        guard let started = controller.chatStatusStartedAt else { return text + " …" }
        return text + String(localized: " seit \(started.formatted(date: .omitted, time: .standard))", bundle: .main)
    }
}
