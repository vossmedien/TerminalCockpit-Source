import CoreDomain
import SwiftUI

/// Claude Code's models come from the chosen account's catalog (the maintained list plus what
/// Claude Code offers the subscription); the configured model stays listed even when missing.
/// "Automatisch (Register)", the default, lets the register choose for the orchestrator and new
/// leads (TC#42); the chosen model is then the fallback. Other providers keep a fixed model.
struct ClaudeCoordinatorModelControls: View {
    @Binding var strategy: OrchestrationModelStrategy
    let models: [RuntimeModelChoice]

    static let efforts = ClaudeModelCatalog.coordinatorEfforts
    static let defaultSelection = OrchestrationModelSelection(
        model: ClaudeModelCatalog.defaultModel, reasoningEffort: "medium", provider: .claudeCode,
    )
    static let defaultStrategy = OrchestrationModelStrategy(kind: .automatic, selection: defaultSelection)

    var body: some View {
        Picker(String(localized: "Modellwahl", bundle: .main), selection: $strategy.kind) {
            Text(String(localized: "Automatisch (Register)", bundle: .main))
                .tag(OrchestrationModelStrategyKind.automatic)
            Text(String(localized: "Fest", bundle: .main)).tag(OrchestrationModelStrategyKind.fixed)
        }
        Picker(modelTitle, selection: selection.model) {
            ForEach(models) { Text(verbatim: $0.title).tag($0.id) }
        }
        Picker("Effort", selection: effortBinding) {
            ForEach(Self.efforts, id: \.self) { Text(verbatim: $0).tag($0) }
        }
        Text(String(
            localized: """
            Bewertet über das gewählte Claude-Konto ohne Tools, MCP und Nutzereinstellungen. \
            API-Routing-Variablen werden nicht übernommen. Der Codex-Account liefert weiterhin \
            Modellkataloge und Kontingentreserve.
            """,
            bundle: .main,
        ))
        .font(.caption).foregroundStyle(.secondary)
        if strategy.kind == .automatic {
            Text(String(
                localized: """
                Orchestrator und neue Leads nehmen das Modell mit dem besten Wert je Kontingent aus dem \
                Register des Claude-Kontos; das gewählte Modell ist der Rückfall. Laufende Sessions wechseln nicht.
                """,
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var modelTitle: String {
        strategy.kind == .automatic
            ? String(localized: "Rückfallmodell", bundle: .main) : String(localized: "Modell", bundle: .main)
    }

    private var selection: Binding<OrchestrationModelSelection> {
        Binding(get: { strategy.selection ?? Self.defaultSelection }, set: { strategy.selection = $0 })
    }

    private var effortBinding: Binding<String> {
        Binding(
            get: { selection.wrappedValue.reasoningEffort ?? "medium" },
            set: { selection.wrappedValue.reasoningEffort = $0 },
        )
    }
}
