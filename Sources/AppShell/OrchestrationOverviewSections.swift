import CoreDomain
import DesignSystem
import SwiftUI

/// Segmented filter for the overview plus a project popup.
struct OrchestrationFilterBar: View {
    @Binding var filter: OrchestrationOverviewFilter
    @Binding var project: String?
    let projects: [String]

    var body: some View {
        HStack(spacing: CockpitSpacing.medium) {
            if filter != .all {
                Button(String(localized: "Alle zeigen", bundle: .main), systemImage: "xmark.circle.fill") {
                    filter = .all
                }
                .buttonStyle(.borderless)
            }
            Spacer(minLength: 0)
            Picker(String(localized: "Projekt", bundle: .main), selection: $project) {
                Text(String(localized: "Alle Projekte", bundle: .main)).tag(String?.none)
                if !projects.isEmpty {
                    Divider()
                }
                ForEach(projects, id: \.self) { name in
                    Text(name).tag(String?.some(name))
                }
            }
            .labelsHidden().fixedSize()
            .accessibilityLabel(String(localized: "Projekt filtern", bundle: .main))
        }
    }
}

/// Section title with a count, the same for every part of the overview.
struct OrchestrationSectionHeader: View {
    let title: String
    let count: Int?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.title3.bold())
            if let count, count > 0 {
                Text(count.formatted()).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
