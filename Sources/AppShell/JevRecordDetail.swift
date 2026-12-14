import AppKit
import CoreDomain
import DesignSystem
import SwiftUI

/// A verdict comparison with separately recorded provenance and effects, then inference metadata.
struct JevRecordDetail: View {
    let record: DecisionRecord
    let close: () -> Void
    var open: (() -> Void)?

    private var comparison: JevComparison {
        JevComparison(record)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    verdicts
                    JevRecordEvidence(projection: JevRecordEvidenceProjection(record))
                    figures
                    Text("Konfidenz ist keine gemessene Trefferquote.")
                        .font(.caption).foregroundStyle(CockpitSignal.secondary)
                    excerpt
                }
                .padding(20)
            }
            if let open {
                Divider()
                Button("Session öffnen", systemImage: "arrow.up.forward.app", action: open)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .padding(16)
            }
        }
        .accessibilityIdentifier("jev.detail")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Urteil prüfen").font(.cockpitSignal(.title3)).foregroundStyle(CockpitSignal.paper)
                Spacer()
                Button("Schließen", systemImage: "xmark", action: close).labelStyle(.iconOnly)
                    .buttonStyle(CockpitIconButtonStyle()).keyboardShortcut(.cancelAction).help("Schließen")
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                JevComparisonBadge(comparison: comparison)
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.project).font(.headline).foregroundStyle(CockpitSignal.paper)
                    Text(verbatim: "\(CockpitJev.siteTitle(record.site)) · "
                        + record.at.formatted(date: .abbreviated, time: .shortened))
                        .font(.callout).foregroundStyle(CockpitSignal.secondary)
                }
                Spacer()
                JevModeTag(mode: record.mode)
            }
        }
    }

    private var verdicts: some View {
        VStack(spacing: 10) {
            JevVerdictCard(
                title: "Jev empfiehlt", value: CockpitJev.verdictTitle(record.verdict), symbol: "sparkles",
                tint: comparison == .differs ? CockpitSignal.review : CockpitSignal.paper,
            )
            JevVerdictCard(
                title: "Regel ohne Jev", value: record.baseline.map(CockpitJev.verdictTitle) ?? "Nicht erfasst",
                symbol: "list.bullet.rectangle", tint: CockpitSignal.info,
            )
            JevVerdictCard(
                title: String(localized: "Vergleichsergebnis", bundle: .main),
                value: record.outcome.map(CockpitJev.verdictTitle) ?? "Noch ungeprüft",
                symbol: "equal.circle", tint: CockpitSignal.secondary,
            )
        }
    }

    private var figures: some View {
        HStack(alignment: .center, spacing: 16) {
            Gauge(value: record.confidence) {
                Text("Konfidenz")
            } currentValueLabel: {
                Text(record.confidence.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
            }
            .gaugeStyle(.accessoryCircularCapacity).tint(CockpitSignal.info)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Kosten").foregroundStyle(CockpitSignal.secondary)
                    Text(JevUsageRow.dollars(record.costUSD))
                }
                GridRow { Text("Modell").foregroundStyle(CockpitSignal.secondary); Text(record.model).lineLimit(1) }
                GridRow {
                    Text("Antwortzeit").foregroundStyle(CockpitSignal.secondary)
                    Text(verbatim: "\(record.latency.formatted(.number.precision(.fractionLength(2)))) s")
                }
            }
            .font(.callout).monospacedDigit()
        }
    }

    @ViewBuilder
    private var excerpt: some View {
        if !record.excerpt.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Bewertete Situation").font(.headline).foregroundStyle(CockpitSignal.paper)
                    Spacer()
                    Button("Kopieren", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(record.excerpt, forType: .string)
                    }
                    .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle()).help("Kopieren")
                }
                Text(record.excerpt).font(.callout.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(CockpitSignal.surfaceRaised, in: RoundedRectangle(
                        cornerRadius: CockpitSignal.rowRadius, style: .continuous,
                    ))
            }
        }
    }
}

struct JevVerdictCard: View {
    let title: String
    let value: String
    let symbol: String
    let tint: Color

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint).frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout).foregroundStyle(CockpitSignal.secondary)
                Text(value).font(.title3.weight(.semibold)).foregroundStyle(CockpitSignal.paper)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(CockpitSignal.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tint.opacity(0.35)))
        .accessibilityElement(children: .combine)
    }
}
