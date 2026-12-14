import CockpitInboxFeature
import CompanionAPI
import DesignSystem
import SwiftUI

/// What the history's summary card needs from the root, as values: a change re-renders the card.
@MainActor
struct CockpitHistorySummaryInputs {
    let sources: [CockpitSessionHistoryItem.Source]
    let summary: CockpitHistorySummaryController
    let targets: [CompanionSummaryTarget]
    let defaultTarget: CompanionSummaryTarget?
    let loadTargets: () async -> Void
    let open: (CockpitSessionHistoryItem.Source) -> Void

    /// The card over the sessions of `projects` (`nil`: every project).
    func card(projects: Set<String>?) -> CockpitHistorySummaryCard {
        CockpitHistorySummaryCard(
            sources: sources.filter { projects?.contains($0.project) ?? true }, summary: summary, targets: targets,
            defaultTarget: defaultTarget, loadTargets: loadTargets, open: open,
        )
    }
}

/// The card "Zusammenfassung" of the history and the session history column: model, scope and the
/// summary action over the existing authorized summary controller. History views are reading views, so
/// "Zusammenfassen" is a capsule, never coral (Signal README, Entscheidung 4).
struct CockpitHistorySummaryCard: View {
    let sources: [CockpitSessionHistoryItem.Source]
    let summary: CockpitHistorySummaryController
    let targets: [CompanionSummaryTarget]
    let defaultTarget: CompanionSummaryTarget?
    let loadTargets: () async -> Void
    let open: (CockpitSessionHistoryItem.Source) -> Void
    @State private var selectedTarget = ""
    @State private var choseTarget = false
    @State private var loading = true
    @State private var notice: String?

    private var target: CompanionSummaryTarget? {
        targets.first { $0.id == selectedTarget }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            Text("Zusammenfassung").font(.headline).foregroundStyle(CockpitSignal.paper)
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack { modelPicker; Spacer(minLength: CockpitSpacing.small); summaryAction }
                VStack(alignment: .leading, spacing: CockpitSpacing.small) { modelPicker; summaryAction }
            }
            Text(scopeText).font(.caption).foregroundStyle(CockpitSignal.secondary)
            if let message = notice ?? summary.notice ?? availabilityNotice {
                Text(message).font(.caption).foregroundStyle(CockpitSignal.secondary).textSelection(.enabled)
            }
            if let result = summary.result {
                CockpitHistorySummaryResultView(result: result, open: open)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cockpitSignalCard(padding: CockpitSpacing.medium)
        .task { await loadTargets(); loading = false; selectDefault() }
        .onChange(of: targets) {
            if target == nil {
                selectedTarget = ""; selectDefault()
            }
        }
        .onChange(of: defaultTarget?.id) {
            if !choseTarget {
                selectDefault()
            }
        }
    }

    private var scopeText: String {
        String(
            localized: "\(sources.count) Sessions · aus erfasstem Ausschnitt · Suche filtert nur die Anzeige",
            bundle: .main,
        )
    }

    private var modelPicker: some View {
        Picker("Zusammenfassungsmodell", selection: Binding(
            get: { selectedTarget }, set: { selectedTarget = $0; choseTarget = true },
        )) {
            Text(loading ? "Modelle laden …" : "Modell wählen").tag("")
            ForEach(targets) {
                Text(RuntimeProviderCatalog.title(.init(rawValue: $0.provider)) + " · " + $0.account + " · " + $0.title)
                    .tag($0.id)
            }
        }
        .labelsHidden().frame(maxWidth: 320).disabled(summary.isBusy || loading)
    }

    @ViewBuilder
    private var summaryAction: some View {
        if summary.isBusy {
            HStack(spacing: CockpitSpacing.small) {
                ProgressView().scaleEffect(0.6).frame(width: 18, height: 18)
                Text(phaseLabel).font(.caption).foregroundStyle(CockpitSignal.secondary)
                Button { summary.cancel() } label: { Image(systemName: "stop.circle") }
                    .buttonStyle(CockpitIconButtonStyle())
                    .help("Generierung abbrechen").accessibilityLabel("Generierung abbrechen")
                    .disabled(summary.phase == .cancelling)
            }
        } else {
            Button {
                do {
                    if let target {
                        try summary.start(sources: sources, target: target); notice = nil
                    }
                } catch { notice = error.localizedDescription }
            } label: { Label("Zusammenfassen", systemImage: "sparkles") }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .accessibilityLabel("Letzte Arbeiten zusammenfassen")
                .help("Fasst die Projekt-/Session-Auswahl zusammen. Die Textsuche filtert nur die Anzeige.")
                .disabled(target == nil || loading || !sources.contains { $0.binding != nil })
        }
    }

    private var phaseLabel: String {
        switch summary.phase {
        case .idle: ""
        case .capturing: String(localized: "Verlauf erfassen …", bundle: .main)
        case .generating: String(localized: "Zusammenfassung erstellen …", bundle: .main)
        case .cancelling: String(localized: "Generierung beenden …", bundle: .main)
        }
    }

    private var availabilityNotice: String? {
        guard !loading, !summary.isBusy else { return nil }
        if !sources.contains(where: { $0.binding != nil }) {
            return String(localized: "Keine aktuelle Quellbindung für diese Auswahl.", bundle: .main)
        }
        if targets.isEmpty {
            return String(localized: "Kein nutzbarer Account mit Zusammenfassungsmodell verfügbar.", bundle: .main)
        }
        if target == nil {
            return defaultTarget == nil
                ? String(localized: "Bitte ein Modell für die Zusammenfassung auswählen.", bundle: .main)
                : String(
                    // swiftlint:disable:next line_length
                    localized: "Das voreingestellte Orchestrator-Modell ist nicht verfügbar. Bitte ein Modell auswählen.",
                    bundle: .main,
                )
        }
        return nil
    }

    private func selectDefault() {
        if !choseTarget, let preferred = defaultTarget, targets.contains(where: { $0.id == preferred.id }) {
            selectedTarget = preferred.id
        }
    }
}

/// Title, loading state and "Erneut lesen": the only part that reads `isLoading`, so the 30-s poll does
/// not re-filter the rows when nothing changed.
struct CockpitHistoryTimelineHeader: View {
    let store: CockpitHistoryTimelineStore
    let refresh: (_ force: Bool) async -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
                Text("Verlauf").font(.cockpitSignal(.largeTitle)).foregroundStyle(CockpitSignal.paper)
                    .accessibilityAddTraits(.isHeader)
                Text("Was passiert ist: Aufträge, Abschlüsse, Releases, Entscheidungen und Nachrichten aller Sessions.")
                    .font(.callout).foregroundStyle(CockpitSignal.secondary)
            }
            Spacer()
            if store.isLoading {
                ProgressView().scaleEffect(0.6).frame(width: 18, height: 18)
                    .accessibilityLabel("Verlauf wird gelesen")
            }
            Button { Task { await refresh(true) } } label: { Label("Erneut lesen", systemImage: "arrow.clockwise") }
                .buttonStyle(CockpitSignalCapsuleButtonStyle()).disabled(store.isLoading)
                .help(store.loadedAt.map {
                    String(localized: "Gelesen \($0.formatted(date: .omitted, time: .shortened))", bundle: .main)
                } ?? String(localized: "Verlauf neu lesen", bundle: .main))
        }
    }
}
