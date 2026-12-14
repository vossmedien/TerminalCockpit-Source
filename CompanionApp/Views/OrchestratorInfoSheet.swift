import CompanionAPI
import SwiftUI

/// Everything about the orchestrator that is not the conversation. Each change keeps its card.
struct OrchestratorInfoSheet: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(\.dismiss) private var dismiss
    @State private var confirmation: PendingAction?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let orchestrator = sync.orchestrator {
                        status(orchestrator)
                    }
                    decisions
                }
                .padding(16)
            }
            .background(AppBackground())
            .navigationTitle("Orchestrator")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Schließen") { dismiss() } } }
            .sheet(item: $confirmation) { action in
                // The receipt stands above the tabs, so this sheet makes way for it.
                ConfirmationCard(action: action) { _ in dismiss() }.presentationDetents([.medium])
            }
        }
    }

    private func status(_ orchestrator: CompanionOrchestratorSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Betriebsart", selection: modeBinding(orchestrator)) {
                Text("Beobachten").tag(CompanionOrchestrationMode.observe)
                Text("Vorschlagen").tag(CompanionOrchestrationMode.suggest)
                Text("Steuern").tag(CompanionOrchestrationMode.steer)
            }
            .pickerStyle(.segmented)
            HStack(spacing: 16) {
                Ring(value: orchestrator.quota, tint: Theme.done, size: 64, lineWidth: 6)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Kontingent").font(.headline)
                    if let tokens = orchestrator.tokensToday {
                        Text("\(tokens.formatted(.number.notation(.compactName))) Tokens heute")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text("\(orchestrator.supervisedSessionIDs.count) Sessions betreut")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            Button {
                confirmation = PendingAction(action: orchestrator.isPaused ? .resumeOrchestration : .pauseOrchestration)
            } label: {
                Label(
                    orchestrator.isPaused ? "Automatik pausiert – Fortsetzen" : "Automatik pausieren",
                    systemImage: orchestrator.isPaused ? "play.fill" : "pause.fill",
                )
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Capsule().fill(Theme.surfaceRaised))
                .foregroundStyle(Theme.paper)
            }
            .buttonStyle(.plain)
        }
        .surfaceCard()
    }

    @ViewBuilder private var decisions: some View {
        let open = sync.sortedQuestions.filter { $0.route == .delegation }
        if !open.isEmpty {
            Text("Offene Entscheidungen").font(.headline)
            ForEach(open, id: \.questionID) { question in
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Monogram(project: question.project, size: 28)
                        Text(question.project).font(.headline)
                    }
                    Text(question.text).font(.subheadline).lineLimit(4)
                    HStack(spacing: 10) {
                        decisionButton("Freigeben", symbol: "checkmark") {
                            confirmation = PendingAction(action: .approveDelegation, questionID: question.questionID)
                        }
                        decisionButton("Ablehnen", symbol: "xmark") {
                            confirmation = PendingAction(action: .declineDelegation, questionID: question.questionID)
                        }
                    }
                }
                .surfaceCard()
            }
        }
    }

    private func decisionButton(
        _ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void,
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Capsule().fill(Theme.surfaceRaised))
                .foregroundStyle(Theme.paper)
        }
        .buttonStyle(.plain)
    }

    private func modeBinding(_ orchestrator: CompanionOrchestratorSnapshot) -> Binding<CompanionOrchestrationMode> {
        Binding {
            orchestrator.mode
        } set: { mode in
            confirmation = PendingAction(action: .setOrchestrationMode, text: mode.rawValue)
        }
    }
}
