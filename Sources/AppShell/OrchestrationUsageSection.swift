import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// What the coordinator, the sessions and the workers used, as the providers reported it:
/// cached input apart, with the model that actually answered.
struct OrchestrationUsageSection: View {
    let controller: OrchestrationController
    let sessions: [WorkspaceSession]
    @State private var showsAllCalls = false
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            Label(String(localized: "Verbrauch", bundle: .main), systemImage: "chart.bar.fill").font(.title3.bold())
            OrchestrationUsageBars(sessions: sessions, reports: CockpitSessionUsage.shared.reports)
            DisclosureGroup(
                String(localized: "Orchestrator, Jev, Sessions und Worker im Detail", bundle: .main),
                isExpanded: $showsDetails,
            ) {
                VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
                    coordinator
                    if CockpitJev.shared.isAvailable, !CockpitJev.shared.recent.isEmpty {
                        Divider()
                        JevUsageRow(jev: CockpitJev.shared)
                    }
                    Divider()
                    sessionRows
                    Divider()
                    workerChanges
                    Divider()
                    DelegationCostByClassSection()
                }
                .padding(.top, CockpitSpacing.small)
            }
        }
        .padding(CockpitSpacing.large)
        .cockpitSignalSurface()
    }

    private var coordinator: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
            let calls = controller.state.calls ?? []
            let total = calls.reduce(TokenUsage.zero) { $0 + $1.usage }
            Text(String(localized: "Orchestrator: \(calls.count) Aufrufe, \(total.summary)", bundle: .main))
                .font(.headline)
            Text(modelLine).font(.caption).foregroundStyle(.secondary)
            ForEach(Array(calls.reversed().prefix(showsAllCalls ? 50 : 5))) { call in
                HStack(spacing: CockpitSpacing.small) {
                    Text(call.date, format: .dateTime.hour().minute()).monospacedDigit()
                    Text(Self.purposeTitle(call.purpose))
                    Text(call.model).foregroundStyle(call.escalated ? Color.orange : Color.secondary)
                    Spacer()
                    Text(Self.detail(call.usage)).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.caption)
            }
            if calls.count > 5 {
                Button(showsAllCalls
                    ? String(localized: "Weniger", bundle: .main)
                    : String(localized: "Alle Aufrufe zeigen", bundle: .main)) { showsAllCalls.toggle() }
                    .buttonStyle(.link).font(.caption)
            }
        }
    }

    private var sessionRows: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
            Text(String(localized: "Sessions", bundle: .main)).font(.headline)
            let rows = sessions.compactMap { session in
                CockpitSessionUsage.shared.reports[session.id].map { (session, $0) }
            }
            if rows.isEmpty {
                Text(String(localized: "Noch kein Verbrauch gelesen.", bundle: .main))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(rows, id: \.0.id) { session, report in
                HStack(spacing: CockpitSpacing.small) {
                    Text("\(session.project) · \(session.session)").lineLimit(1)
                    Text(report.model ?? "–").foregroundStyle(.secondary)
                    Spacer()
                    Text(Self.detail(report.usage)).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        }
    }

    private var workerChanges: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
            let accepted = CockpitWorkerLinks.shared.acceptedChanges
            let costs = accepted.compactMap(\.cost)
            let average = costs.isEmpty ? nil : costs.reduce(.zero, +).total / costs.count
            Text(String(localized: "Übernommene Worker-Änderungen: \(accepted.count)", bundle: .main))
                .font(.headline)
            if let average {
                Text(String(
                    localized: "Kosten pro übernommener Änderung: \(TokenUsage.format(average)) Tokens",
                    bundle: .main,
                ))
                .font(.caption)
            }
            ForEach(accepted, id: \.delegationID) { link in
                HStack(spacing: CockpitSpacing.small) {
                    Text(link.delegationID).monospaced()
                    Text(WorkerProvider(link.provider)?.title ?? link.provider)
                    Text(link.model ?? "–").foregroundStyle(.secondary)
                    Spacer()
                    Text(link.cost.map(Self.detail) ?? "–").monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        }
    }

    private var modelLine: String {
        let settings = controller.state.settings
        let routine = settings.coordinatorModel(escalated: false, catalog: controller.coordinatorModelIDs)?.model
            ?? "Standard"
        let escalation = settings.coordinatorModel(escalated: true)?.model ?? "Standard"
        return String(
            localized: "Routine: \(routine) · Eskalation oder nach zwei Fehlversuchen: \(escalation)",
            bundle: .main,
        )
    }

    static func detail(_ usage: TokenUsage) -> String {
        "\(TokenUsage.format(usage.input)) neu · \(TokenUsage.format(usage.cachedInput)) gecacht · "
            + "\(TokenUsage.format(usage.cacheWrite)) Cache-Schreiben · \(TokenUsage.format(usage.output)) Ausgabe"
    }

    static func purposeTitle(_ purpose: OrchestratorCallRecord.Purpose) -> String {
        switch purpose {
        case .assessment: String(localized: "Bewertung", bundle: .main)
        case .chat: String(localized: "Chat", bundle: .main)
        case .sessionRequest: String(localized: "Anfrage", bundle: .main)
        }
    }
}
