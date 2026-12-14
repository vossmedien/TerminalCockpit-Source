import CockpitInboxFeature
import DesignSystem
import PerformanceSupport
import SwiftUI

/// Root owns presentation and composition. Opening and explicit refresh are the only measurements.
/// Ressourcen (artboard `Werkzeuge`): title with "Neu messen" and "Fertig" (Esc), key figures, Signal cards.
public struct CockpitResourceView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var controller: CockpitResourceController

    public init(controller: CockpitResourceController) {
        _controller = State(initialValue: controller)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if controller.isMeasuring {
                    HStack(spacing: 6) {
                        AccountBusyIndicator()
                        Text(String(localized: "Ressourcen werden gemessen …", bundle: .main))
                    }
                    .font(.callout).foregroundStyle(CockpitSignal.secondary)
                    .accessibilityElement(children: .combine)
                }
                if let notice = controller.notice {
                    Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(CockpitSignal.actionText)
                }
                if let measurement = controller.measurement {
                    CockpitResourceFigures(measurement: measurement)
                }
                CockpitResourceSystemStatus()
                if let measurement = controller.measurement, let labels = controller.labels {
                    snapshot(measurement, labels: labels)
                } else {
                    ForEach(controller.controlRows()) { row in
                        CockpitResourceCard(row.title) { CockpitResourceControlRowView(row: row) }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(CockpitSignal.paper)
        .frame(minWidth: 580, minHeight: 420)
        .task { await controller.refresh() }
        .onDisappear { controller.invalidate() }
    }

    private var header: some View {
        HStack(spacing: CockpitSpacing.small) {
            Text(String(localized: "Ressourcen", bundle: .main))
                .font(.cockpitSignal(.title2))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(String(localized: "Neu messen", bundle: .main), systemImage: "arrow.clockwise") {
                Task { await controller.refresh() }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(CockpitIconButtonStyle())
            .help(String(localized: "Neu messen", bundle: .main))
            .disabled(controller.isMeasuring)
            Button(String(localized: "Fertig", bundle: .main)) { dismiss() }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("resources.done")
        }
    }

    @ViewBuilder private func snapshot(
        _ measurement: ProcessResourceMeasurement, labels: CockpitResourceLabels,
    ) -> some View {
        let inventory = measurement.inventory
        LabeledContent(String(localized: "Messzeit", bundle: .main)) {
            Text(inventory.capturedAt, format: .dateTime.day().month().hour().minute().second())
            Text(inventory.capturedAt, style: .relative)
        }.font(.caption).foregroundStyle(CockpitSignal.secondary)
        if !measurement.isComplete {
            Label(String(localized: "Messung unvollständig", bundle: .main), systemImage: "exclamationmark.triangle")
                .foregroundStyle(CockpitSignal.workingText)
        }
        CockpitResourceCard {
            CockpitResourceMetricRow(
                title: String(localized: "Gesamter beobachteter Prozessbaum", bundle: .main),
                metrics: inventory.knownTotal.processCount > 0 ? inventory.knownTotal : nil,
                isPartial: !measurement.isComplete,
            )
            if inventory.knownTotal.processCount > 0, let capacity = inventory.knownTotal
                .capacityPercent(logicalProcessorCount: inventory.logicalProcessorCount) {
                let percent = capacity.formatted(.number.precision(.fractionLength(1)))
                Text(String(
                    localized: "\(percent) % von \(inventory.logicalProcessorCount) logischen Kernen",
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
        }
        projects(measurement, labels: labels)
        let ownerIDs = Set(measurement.inventory.owners.map(\.id))
        ForEach(controller.controlRows().filter { !ownerIDs.contains($0.id) }) { row in
            CockpitResourceCard(row.title) { CockpitResourceControlRowView(row: row) }
        }
        infrastructure(measurement, labels: labels)
        sources(measurement, labels: labels)
        Text(String(
            localized: "CPU: ps-Schätzung bis 1 Minute; 100 % = ein Kern. RSS ist keine physische RAM-Gesamtsumme.",
            bundle: .main,
        ))
        .font(.caption).foregroundStyle(CockpitSignal.secondary)
    }

    private func projects(_ measurement: ProcessResourceMeasurement, labels: CockpitResourceLabels) -> some View {
        let identifiers = Set(measurement.inventory.owners.compactMap(\.projectID)).sorted()
        let controls = Dictionary(controller.controlRows().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ForEach(identifiers, id: \.self) { projectID in
            CockpitResourceCard {
                CockpitResourceMetricRow(
                    title: labels.projects[projectID] ?? String(localized: "Projekt ohne Namen", bundle: .main),
                    metrics: projectMetrics(projectID, measurement: measurement),
                    isPartial: !measurement.isComplete,
                )
                Divider()
                ForEach(measurement.inventory.owners.filter { $0.projectID == projectID }, id: \.id) { owner in
                    CockpitResourceOwnerRow(
                        owner: owner, measurement: measurement, labels: labels,
                        isAttached: measurement.observation.attachedOwnerIDs.contains(owner.id),
                    )
                    if let row = controls[owner.id] {
                        CockpitResourceControlRowView(row: row)
                    }
                }
            }
        }
    }

    private func infrastructure(_ measurement: ProcessResourceMeasurement, labels: CockpitResourceLabels) -> some View {
        CockpitResourceCard {
            ForEach(measurement.inventory.owners.filter { $0.projectID == nil }, id: \.id) { owner in
                CockpitResourceOwnerRow(
                    owner: owner, measurement: measurement, labels: labels,
                    isAttached: measurement.observation.attachedOwnerIDs.contains(owner.id),
                )
            }
            CockpitResourceMetricRow(
                title: String(localized: "Gemeinsam genutzte Prozesse", bundle: .main),
                metrics: try? measurement.knownSharedMetrics(), isPartial: !measurement.isComplete,
            )
            CockpitResourceMetricRow(
                title: String(localized: "Nicht zugeordnete Prozesse", bundle: .main),
                metrics: try? measurement.knownUnassignedMetrics(), isPartial: !measurement.isComplete,
            )
            Text(String(
                localized: "Projekt- und Sessionzeilen sind Teilansichten. Nur die Gesamtsumme zählt jede PID einmal.",
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
    }

    private func sources(_ measurement: ProcessResourceMeasurement, labels: CockpitResourceLabels) -> some View {
        DisclosureGroup(String(localized: "Messquellen und Zuordnung", bundle: .main)) {
            ForEach(measurement.observation.sources, id: \.id) { source in
                HStack {
                    Text(verbatim: labels.sources[source.id] ?? String(localized: "Quelle ohne Namen", bundle: .main))
                    Text(sourceState(source.state))
                    if let date = source.observedAt {
                        Text(date, format: .dateTime.hour().minute().second())
                    }
                }.font(.caption)
            }
            if !measurement.inventory.issues.isEmpty {
                Text(String(
                    localized: "\(measurement.inventory.issues.count) Prozessidentitäten unvollständig oder geändert.",
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(CockpitSignal.workingText)
            }
        }
    }

    private func sourceState(_ state: ProcessResourceObservation.Source.State) -> String {
        switch state {
        case .available: String(localized: "Beobachtet", bundle: .main)
        case .absent: String(localized: "Nicht vorhanden", bundle: .main)
        case .unavailable: String(localized: "Nicht verfügbar", bundle: .main)
        case .transitioning: String(localized: "Zuordnung im Wechsel", bundle: .main)
        }
    }

    private func projectMetrics(
        _ projectID: String, measurement: ProcessResourceMeasurement,
    ) -> ProcessResourceMetrics? {
        let owners = measurement.inventory.owners.filter { $0.projectID == projectID }
        guard owners.contains(where: { !measurement.unobservedOwnerIDs.contains($0.id) }) else { return nil }
        return try? measurement.inventory.knownMetrics(forProjectID: projectID)
    }
}
