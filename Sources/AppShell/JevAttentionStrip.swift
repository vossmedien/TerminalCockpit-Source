import CoreDomain
import DesignSystem
import SwiftUI

/// The verdicts of the last day that differ or acted, as cards that set Jev beside what happened.
struct JevAttentionStrip: View {
    let records: [DecisionRecord]
    let select: (UUID) -> Void
    let showAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Braucht Aufmerksamkeit").font(.cockpitSignal(.title3)).foregroundStyle(CockpitSignal.paper)
                if records.count > 3 {
                    CockpitSignalCount(records.count)
                }
                Spacer()
                if !records.isEmpty {
                    Button("Alle Abweichungen", systemImage: "chevron.right", action: showAll)
                        .labelStyle(.titleAndIcon).buttonStyle(CockpitSignalCapsuleButtonStyle())
                }
            }
            if records.isEmpty {
                Label(
                    "Nichts offen. Keine Abweichungen oder Eingriffe in den letzten 24 Stunden.",
                    systemImage: "checkmark.circle",
                )
                .foregroundStyle(CockpitSignal.secondary).padding(.vertical, 4)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 12)], spacing: 12) {
                    ForEach(records.prefix(3)) { record in
                        Button { select(record.id) } label: { JevAttentionCard(record: record) }
                            .buttonStyle(CockpitRowButtonStyle(showsHover: false))
                    }
                }
            }
        }
    }
}

struct JevAttentionCard: View {
    let record: DecisionRecord

    private var comparison: JevComparison {
        JevComparison(record)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                JevComparisonBadge(comparison: comparison)
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.project).font(.headline).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                    Text(CockpitJev.siteTitle(record.site)).font(.callout).foregroundStyle(CockpitSignal.secondary)
                }
                Spacer(minLength: 6)
                Text(comparison == .differs ? "Abweichung" : "Eingriff")
                    .font(.caption.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 3)
                    .foregroundStyle(comparison == .differs ? CockpitSignal.review : CockpitSignal.info)
                    .overlay(Capsule().stroke(
                        comparison == .differs ? CockpitSignal.review : CockpitSignal.info, lineWidth: 1,
                    ))
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow {
                    Text("Jev").foregroundStyle(CockpitSignal.secondary)
                    Text(CockpitJev.verdictTitle(record.verdict)).fontWeight(.semibold)
                        .foregroundStyle(comparison == .differs ? CockpitSignal.review : CockpitSignal.paper)
                }
                GridRow {
                    Text("Tatsächlich").foregroundStyle(CockpitSignal.secondary)
                    Text(record.outcome.map(CockpitJev.verdictTitle) ?? "noch offen").fontWeight(.semibold)
                        .foregroundStyle(record.outcome == nil ? CockpitSignal.secondary : CockpitSignal.doneText)
                }
            }
            .font(.callout)
            Text(record.at, format: .dateTime.weekday(.abbreviated).hour().minute())
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(CockpitSignal.surfaceRaised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}
