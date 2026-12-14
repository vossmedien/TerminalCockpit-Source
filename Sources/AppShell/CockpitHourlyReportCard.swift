import AppKit
import DesignSystem
import LeitstandFeature
import LeitstandRelayAdapter
import SwiftUI

/// Hourly report in the Mac app's history view (`⌘Y`): compact numbers (TC#322) and, when the relay sends
/// one, the hour as prose per project (TC#339).
struct CockpitHourlyReportCard: View {
    @State private var report: LeitstandHourlyReport?
    @State private var loading = false

    private var dashboardAddress: String? {
        LeitstandSetting.isEnabled ? LeitstandSetting.dashboardURL?.absoluteString : nil
    }

    var body: some View {
        if let address = dashboardAddress {
            VStack(alignment: .leading, spacing: CockpitSpacing.small) {
                header
                if let report, let sampledAt = report.sampledAt {
                    CockpitHourlyReportContent(report: report, sampledAt: sampledAt)
                } else {
                    Text(loading ? "Stündlicher Bericht wird gelesen …" : "Noch keine Stundenprobe vom Relay.")
                        .font(.caption)
                        .foregroundStyle(CockpitSignal.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .cockpitSignalCard(padding: CockpitSpacing.medium)
            .task(id: address) { await load(from: address) }
        }
    }

    private var header: some View {
        HStack(spacing: CockpitSpacing.small) {
            Label("Stündliche Zusammenfassung", systemImage: "chart.bar.xaxis")
                .font(.headline)
                .foregroundStyle(CockpitSignal.paper)
            Spacer()
            Button("Im Web öffnen") {
                if let base = LeitstandSetting.dashboardURL,
                   let url = URL(string: "/verlauf#bericht", relativeTo: base) {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
        }
    }

    private func load(from address: String) async {
        loading = true
        defer { loading = false }
        if let loaded = try? await LeitstandHourlyReportClient.fetch(from: address) {
            report = loaded
        }
    }
}

/// The loaded report: numbers, warnings and, when present, the hour as prose.
struct CockpitHourlyReportContent: View {
    let report: LeitstandHourlyReport
    let sampledAt: Date

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            statsRow
            ForEach(Array(report.warnings.enumerated()), id: \.offset) { _, warning in
                Label(warning.summaryText, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(CockpitSignal.actionText)
            }
            if let narrative = report.narrative, narrative.hasContent {
                Divider().overlay(CockpitSignal.stroke)
                CockpitHourlyNarrativeView(narrative: narrative)
            }
        }
    }

    private var statsRow: some View {
        let burn = report.burn1h.formatted(.number.precision(.fractionLength(0 ... 1)))
        let mix = report.activeModelTotals.prefix(4).map { "\($0.family) \($0.count)" }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 6) {
            Text(
                "Stand \(sampledAt.formatted(date: .omitted, time: .shortened)) Uhr · "
                    + "0 LLM-Tokens"
                    + (report.isStale ? " · Mac offline" : ""),
            )
            .font(.caption)
            .foregroundStyle(CockpitSignal.secondary)
            HStack(spacing: CockpitSpacing.large) {
                stat("Kontingent 1 h", "\(burn) %")
                stat("Aufgaben", "\(report.done1h) (24 h: \(report.done24h))")
                stat("Umgesetzt", "\(report.implemented1h) (24 h: \(report.implemented24h))")
                stat("Limitwechsel", "\(report.limitSwitches.h1)")
                if let deploys = report.deploys {
                    stat("VPS-Deploys", deploys.summaryText)
                }
            }
            if let deploys = report.deploys, !deploys.h24.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(deploys.h24.prefix(5).enumerated()), id: \.offset) { _, deploy in
                        Text("Deploy: \(deploy.lineText)")
                            .font(.caption)
                            .foregroundStyle(deploy.succeeded ? CockpitSignal.secondary : CockpitSignal.actionText)
                    }
                }
                .accessibilityIdentifier("history.hourlyReport.deploys")
            }
            if !mix.isEmpty {
                Text("Modell-Mix: \(mix)")
                    .font(.caption)
                    .foregroundStyle(CockpitSignal.secondary)
            }
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(CockpitSignal.secondary)
            Text(value).font(.subheadline.weight(.semibold).monospacedDigit()).foregroundStyle(CockpitSignal.paper)
        }
    }
}

/// TC#339: the hour as prose — one headline, then per project a short text and its item groups, two per row.
struct CockpitHourlyNarrativeView: View {
    let narrative: LeitstandHourlyReport.Narrative

    private var rows: [[LeitstandHourlyReport.Narrative.Section]] {
        stride(from: 0, to: narrative.sections.count, by: 2).map {
            Array(narrative.sections[$0 ..< min($0 + 2, narrative.sections.count)])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            Text(narrative.sourceLabel)
                .font(.caption)
                .foregroundStyle(CockpitSignal.secondary)
            Text(narrative.headline)
                .font(.subheadline.weight(narrative.isEmptyHour ? .regular : .semibold))
                .foregroundStyle(narrative.isEmptyHour ? CockpitSignal.secondary : CockpitSignal.paper)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: CockpitSpacing.large) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, section in
                        sectionView(section)
                    }
                    if row.count == 1, narrative.sections.count > 1 {
                        Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                    }
                }
            }
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("history.hourlyReport.narrative")
    }

    private func sectionView(_ section: LeitstandHourlyReport.Narrative.Section) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(section.project)
                .font(.callout.weight(.semibold))
                .foregroundStyle(CockpitSignal.paper)
            Text(section.summary)
                .font(.callout)
                .lineSpacing(2)
                .foregroundStyle(CockpitSignal.paper.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)
            ForEach(section.groups, id: \.kind) { group in
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.kind.title.uppercased())
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(color(for: group.kind))
                    ForEach(Array(group.items.enumerated()), id: \.offset) { _, item in
                        Text("• \(item)")
                            .font(.caption)
                            .foregroundStyle(CockpitSignal.paper)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func color(for kind: LeitstandHourlyReport.Narrative.Group.Kind) -> Color {
        switch kind {
        case .done: CockpitSignal.doneText
        case .ready: CockpitSignal.info
        case .waiting: CockpitSignal.workingText
        }
    }
}
