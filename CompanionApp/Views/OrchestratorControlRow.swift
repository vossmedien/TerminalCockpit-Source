import CompanionAPI
import SwiftUI

/// The orchestrator's state above the conversations, with its pause and its mode. Each change keeps
/// its confirmation card; the Mac executes it.
struct OrchestratorControlRow: View {
    let orchestrator: CompanionOrchestratorSnapshot
    @Environment(CompanionSync.self) private var sync
    @State private var confirmation: PendingAction?
    @State private var showsInfo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle().fill(orchestrator.isPaused ? Theme.working : Theme.done).frame(width: 9, height: 9)
                    .accessibilityHidden(true)
                Text(orchestrator.isPaused ? "Orchestrator pausiert" : "Orchestrator läuft")
                    .font(.subheadline.weight(.bold))
                Spacer(minLength: 8)
                Text(verbatim: orchestrator.mode.title).font(.footnote).foregroundStyle(Theme.secondary)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 10) {
                control(orchestrator.isPaused ? "Fortsetzen" : "Pausieren", identifier: "orchestrator.pause") {
                    confirmation = PendingAction(
                        action: orchestrator.isPaused ? .resumeOrchestration : .pauseOrchestration,
                    )
                }
                .disabled(!sync.canSteer)
                control("Modus ändern", identifier: "orchestrator.mode") { showsInfo = true }
            }
        }
        .padding(.vertical, 6)
        .listRowBackground(Theme.surface)
        .sheet(item: $confirmation) { ConfirmationCard(action: $0).presentationDetents([.medium]) }
        .sheet(isPresented: $showsInfo) { OrchestratorInfoSheet().presentationDetents([.large]) }
    }

    private func control(
        _ title: LocalizedStringKey, identifier: String, action: @escaping () -> Void,
    ) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.paper)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Capsule().fill(Theme.surfaceRaised))
        }
        // Borderless, so each button in the list row takes its own tap.
        .buttonStyle(.borderless)
        .accessibilityIdentifier(identifier)
    }
}
