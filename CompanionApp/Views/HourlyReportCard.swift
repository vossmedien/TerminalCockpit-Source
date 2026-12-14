import LeitstandFeature
import LeitstandRelayAdapter
import SwiftUI

/// Hourly summary on "Jetzt": the hour as prose (TC#339) when the relay sends it, plus compact numbers (TC#322).
/// Fetches `/api/report` directly from the configured relay URL whenever the app is in front.
struct HourlyReportCard: View {
    let dashboardURL: String?
    @State private var report: LeitstandHourlyReport?
    @State private var showsDetails = false

    /// `report` seeds the card before the first fetch (lab renders with invented data).
    init(dashboardURL: String?, report: LeitstandHourlyReport? = nil) {
        self.dashboardURL = dashboardURL
        _report = State(initialValue: report)
    }

    var body: some View {
        if LeitstandHourlyReport.reportURL(from: dashboardURL) != nil {
            Button { showsDetails = true } label: {
                VStack(alignment: .leading, spacing: 10) {
                    header
                    if let report, report.sampledAt != nil {
                        if let narrative = report.narrative, narrative.hasContent {
                            narrativePreview(narrative)
                        }
                        statsRow(report)
                        if let first = report.warnings.first {
                            Label(first.summaryText, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(Theme.actionText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text("Stündlicher Bericht wird geladen …")
                            .font(.caption)
                            .foregroundStyle(Theme.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .surfaceCard()
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("now.hourlyReport")
            .task(id: dashboardURL) { await load() }
            .sheet(isPresented: $showsDetails) {
                HourlyReportSheet(dashboardURL: dashboardURL, report: $report, reload: load)
            }
        }
    }

    private var header: some View {
        HStack {
            Label("Stündliche Zusammenfassung", systemImage: "chart.bar.xaxis")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.paper)
            Spacer(minLength: 6)
            if let sampledAt = report?.sampledAt {
                Text(sampledAt.formatted(date: .omitted, time: .shortened))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Theme.secondary)
        }
    }

    /// Headline and the first project's text; the sheet shows every project.
    private func narrativePreview(_ narrative: LeitstandHourlyReport.Narrative) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(narrative.headline)
                .font(.subheadline)
                .foregroundStyle(narrative.isEmptyHour ? Theme.secondary : Theme.paper)
            if let first = narrative.sections.first {
                Text("\(Text(first.project).fontWeight(.semibold).foregroundStyle(Theme.paper)): \(first.summary)")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(3)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("now.hourlyReport.narrative")
    }

    private func statsRow(_ report: LeitstandHourlyReport) -> some View {
        HStack(spacing: 8) {
            metric("Kontingent", value: "\(report.burn1h.formatted(.number.precision(.fractionLength(0 ... 1)))) %")
            metric("Aufgaben", value: "\(report.done1h)")
            metric("Umgesetzt", value: "\(report.implemented1h)")
            metric("Limits", value: "\(report.limitSwitches.h1)")
            if let deploys = report.deploys {
                metric("Deploys", value: "\(deploys.h1.count)")
            }
        }
    }

    private func metric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(Theme.secondary)
            Text(value).font(.headline.monospacedDigit()).foregroundStyle(Theme.paper)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @Sendable
    private func load() async {
        if let loaded = try? await LeitstandHourlyReportClient.fetch(from: dashboardURL) {
            report = loaded
        }
    }
}

private struct HourlyReportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let dashboardURL: String?
    @Binding var report: LeitstandHourlyReport?
    let reload: @Sendable () async -> Void

    var body: some View {
        NavigationStack {
            List {
                if let report, let sampledAt = report.sampledAt {
                    if let narrative = report.narrative, narrative.hasContent {
                        HourlyNarrativeSections(narrative: narrative)
                    }
                    Section("Stand \(sampledAt.formatted(date: .omitted, time: .shortened)) Uhr · 0 LLM-Tokens") {
                        LabeledContent(
                            "Kontingent letzte Std.",
                            value: "\(report.burn1h.formatted(.number.precision(.fractionLength(0 ... 1)))) %",
                        )
                        LabeledContent("Aufgaben fertig", value: "\(report.done1h) (24 h: \(report.done24h))")
                        LabeledContent(
                            "Tickets umgesetzt",
                            value: "\(report.implemented1h) (24 h: \(report.implemented24h))",
                        )
                        LabeledContent(
                            "Limitwechsel",
                            value: "\(report.limitSwitches.h1) (24 h: \(report.limitSwitches.h24))",
                        )
                    }
                    if let deploys = report.deploys, !deploys.h24.isEmpty {
                        Section("VPS-Deploys (\(deploys.summaryText))") {
                            ForEach(Array(deploys.h24.prefix(10).enumerated()), id: \.offset) { _, deploy in
                                Text(deploy.lineText)
                                    .foregroundStyle(deploy.succeeded ? Theme.secondary : Theme.actionText)
                            }
                        }
                        .accessibilityIdentifier("now.hourlyReport.deploys")
                    }
                    if !report.warnings.isEmpty {
                        Section("Hinweise") {
                            ForEach(Array(report.warnings.enumerated()), id: \.offset) { _, warning in
                                Text(warning.summaryText).foregroundStyle(Theme.actionText)
                            }
                        }
                    }
                    if !report.activeModelTotals.isEmpty {
                        Section("Aktiver Modell-Mix") {
                            ForEach(report.activeModelTotals, id: \.family) { item in
                                LabeledContent(item.family, value: "\(item.count)")
                            }
                        }
                    }
                    if !report.projects.isEmpty {
                        Section("Projekte (24 Std.)") {
                            ForEach(report.projects, id: \.project) { row in
                                LabeledContent(
                                    row.project,
                                    value: "\(row.h24.done) Aufgaben · \(row.h24.implemented) umgesetzt",
                                )
                            }
                        }
                    }
                } else {
                    Text("Kein stündlicher Bericht vom Relay verfügbar.")
                        .foregroundStyle(Theme.secondary)
                }
            }
            .navigationTitle("Stündlicher Bericht")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
            .refreshable { await reload() }
            .task(id: dashboardURL) { await reload() }
        }
    }
}

/// TC#339: the hour as prose in the sheet — headline, then one section per project with its item groups.
struct HourlyNarrativeSections: View {
    let narrative: LeitstandHourlyReport.Narrative

    var body: some View {
        Section {
            Text(narrative.headline)
                .font(.body.weight(narrative.isEmptyHour ? .regular : .semibold))
                .foregroundStyle(narrative.isEmptyHour ? Theme.secondary : Theme.paper)
                .accessibilityIdentifier("hourlyReport.narrative.headline")
        } header: {
            Text("Letzte Stunde")
        } footer: {
            Text(narrative.sourceLabel)
        }
        ForEach(Array(narrative.sections.enumerated()), id: \.offset) { _, section in
            Section(section.project) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(section.summary)
                        .font(.body)
                        .lineSpacing(2)
                        .foregroundStyle(Theme.paper)
                    ForEach(section.groups, id: \.kind) { group in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(group.kind.title.uppercased())
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(color(for: group.kind))
                            ForEach(Array(group.items.enumerated()), id: \.offset) { _, item in
                                Text("• \(item)").font(.subheadline).foregroundStyle(Theme.paper)
                            }
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 4)
                .textSelection(.enabled)
            }
        }
    }

    private func color(for kind: LeitstandHourlyReport.Narrative.Group.Kind) -> Color {
        switch kind {
        case .done: Theme.doneText
        case .ready: Theme.info
        case .waiting: Theme.workingText
        }
    }
}
