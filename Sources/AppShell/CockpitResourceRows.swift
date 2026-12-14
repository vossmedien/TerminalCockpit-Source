import DesignSystem
import Foundation
import PerformanceSupport
import SwiftUI

struct CockpitResourceMetricRow: View {
    let title: String
    let metrics: ProcessResourceMetrics?
    let isPartial: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                heading
                Spacer(minLength: 16)
                values
            }
            VStack(alignment: .leading, spacing: 6) {
                heading
                values
            }
        }
        .padding(.vertical, 4)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title).lineLimit(nil)
            if isPartial {
                Text(String(localized: "Bekannte Teilsumme", bundle: .main))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
        }
    }

    private var values: some View {
        HStack(spacing: 16) {
            Text(metrics.map { $0.cpuPercent.formatted(.number.precision(.fractionLength(1))) + " % CPU" } ?? "– CPU")
            Text(metrics.map { Self.rss($0.rssKilobytes) + " RSS" } ?? "– RSS")
            Text(metrics?.footprintBytes.map { Self.rss(Int($0 / 1024)) + " Footprint" }
                ?? String(localized: "Footprint unbekannt", bundle: .main))
            if let metrics {
                Text(String(localized: "\(metrics.processCount) Prozesse", bundle: .main))
            } else {
                Text(String(localized: "Nicht beobachtet", bundle: .main))
            }
        }
        .font(.callout.monospacedDigit())
        .fixedSize(horizontal: false, vertical: true)
    }

    static func rss(_ kilobytes: Int) -> String {
        (Double(kilobytes) / 1024).formatted(.number.precision(.fractionLength(1))) + " MiB"
    }
}

struct CockpitResourceOwnerRow: View {
    let owner: ProcessResourceOwner
    let measurement: ProcessResourceMeasurement
    let labels: CockpitResourceLabels
    var isAttached = false

    var body: some View {
        DisclosureGroup {
            ForEach(processes, id: \.processIdentifier) { process in
                CockpitResourceMetricRow(
                    title: "PID \(process.processIdentifier)", metrics: process.metrics,
                    isPartial: process.metrics == nil,
                )
                if process.isShared {
                    Text(String(localized: "Gemeinsam genutzt; nicht in der Session-Teilsumme.", bundle: .main))
                        .font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
            }
        } label: {
            CockpitResourceMetricRow(
                title: labels.owners[owner.id] ?? String(localized: "Session ohne Namen", bundle: .main),
                metrics: measurement.unobservedOwnerIDs.contains(owner.id)
                    ? nil : try? measurement.inventory.knownMetrics(forOwnerID: owner.id),
                isPartial: !measurement.isComplete,
            )
            Text(isAttached
                ? String(localized: "Angehängt · nicht erntbar", bundle: .main)
                : String(localized: "Exklusiv zugeordnete Prozesse", bundle: .main))
                .font(.caption)
                .foregroundStyle(isAttached ? CockpitSignal.workingText : CockpitSignal.secondary)
        }
    }

    private var processes: [ProcessResourceUsage] {
        measurement.inventory.processes.filter { $0.ownerIDs.contains(owner.id) }
    }
}

/// A Signal card in place of `GroupBox`: surface, outline, radius 16, an optional caption title.
struct CockpitResourceCard<Content: View>: View {
    private let title: String?
    private let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            if let title {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
            }
            content
        }
        .padding(CockpitSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
    }
}

/// The three key figures above the cards: machine load, processes and resident memory of the tree.
struct CockpitResourceFigures: View {
    let measurement: ProcessResourceMeasurement

    var body: some View {
        let total = measurement.inventory.knownTotal
        let load = total.processCount > 0
            ? total.capacityPercent(logicalProcessorCount: measurement.inventory.logicalProcessorCount) : nil
        HStack(spacing: CockpitSpacing.small) {
            figure(
                load.map { $0.formatted(.number.precision(.fractionLength(0))) + " %" } ?? "–",
                String(localized: "Rechnerlast", bundle: .main), color: load.map(Self.loadColor) ?? CockpitSignal.paper,
            )
            figure(
                "\(measurement.inventory.owners.count(where: { $0.projectID != nil }))",
                String(localized: "Sessions", bundle: .main),
            )
            figure(
                total.processCount > 0 ? CockpitResourceMetricRow.rss(total.rssKilobytes) : "–",
                String(localized: "RSS gesamt", bundle: .main),
            )
        }
    }

    private func figure(_ value: String, _ title: String, color: Color = CockpitSignal.paper) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: value).font(.cockpitSignal(.title2)).monospacedDigit().foregroundStyle(color)
            Text(title).font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
        .padding(CockpitSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
        .accessibilityElement(children: .combine)
    }

    /// Load of the observed tree in its role: tight from 60 %, used up from 85 % (artboard `Werkzeuge`).
    static func loadColor(_ percent: Double) -> Color {
        percent >= 85 ? CockpitSignal.actionText : percent >= 60 ? CockpitSignal.workingText : CockpitSignal.paper
    }
}
