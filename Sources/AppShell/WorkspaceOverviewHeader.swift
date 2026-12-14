import CockpitInboxFeature
import DesignSystem
import ReleaseChannelFeature
import SwiftUI

struct WorkspaceOverviewHeader: View {
    let presentation: WorkspaceOverviewPresentation
    let visibleCount: Int
    let closedCount: Int
    let activityCounts: [SessionActivityFilter: Int]
    @Binding var activityFilter: SessionActivitySelection
    @State private var showsActivityFilter = false
    var arrange: (() -> Void)?
    var newSession: NewSessionActions?
    var projectLeadHeader: AnyView?

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            OverviewHeaderLayout(spacing: CockpitSpacing.large, minimumLeadingWidth: 220) {
                identity
                controls
            }
            if let projectLeadHeader {
                projectLeadHeader
            }
        }
        .padding(CockpitSpacing.large)
        .cockpitSignalSurface()
        .accessibilityElement(children: .contain)
    }

    private var identity: some View {
        HStack(spacing: CockpitSpacing.medium) {
            Image(systemName: presentation.symbol)
                .font(.title2.weight(.semibold))
                .foregroundStyle(CockpitSignal.paper)
                .frame(width: 42, height: 42)
                .background(
                    CockpitSignal.surfaceRaised,
                    in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.eyebrow)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(CockpitSignal.secondary)
                Text(presentation.title)
                    .font(.cockpitSignal(.title2))
                    .foregroundStyle(CockpitSignal.paper)
                Text(presentation.message)
                    .font(.callout)
                    .foregroundStyle(CockpitSignal.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minWidth: 0, alignment: .leading)
        }
        .frame(minWidth: 0, alignment: .leading)
    }

    private var controls: some View {
        OverviewHeaderLayout(spacing: CockpitSpacing.small) {
            activityPicker
            HStack(spacing: CockpitSpacing.small) {
                metrics
                arrangeButton
                newSessionButton
            }
        }
    }

    @ViewBuilder
    private var newSessionButton: some View {
        if let newSession {
            Button(action: newSession.quick) {
                Label(String(localized: "Neue Session …", bundle: .main), systemImage: "plus.circle.fill")
            }
            .buttonStyle(CockpitSignalActionButtonStyle())
            .fixedSize()
            .help(String(localized: "Aufgabe für eine neue Session erfassen (⇧⌘N)", bundle: .main))
        }
    }

    @ViewBuilder
    private var arrangeButton: some View {
        if let arrange {
            Button(action: arrange) {
                Label(String(localized: "Anordnen", bundle: .main), systemImage: "rectangle.grid.2x2")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(CockpitIconButtonStyle())
            .fixedSize()
            .help(String(localized: "Alle Kacheln gleichmäßig über den sichtbaren Bereich verteilen", bundle: .main))
            .accessibilityLabel(String(localized: "Anordnen", bundle: .main))
        }
    }

    private var activityPicker: some View {
        Button { showsActivityFilter.toggle() } label: {
            Label("\(activityFilter.title) · \(visibleCount) sichtbar", systemImage: "line.3.horizontal.decrease")
        }
        .buttonStyle(CockpitSignalCapsuleButtonStyle())
        .fixedSize(horizontal: true, vertical: false)
        .help(String(localized: "Sessions nach dem angezeigten Kachelstatus filtern", bundle: .main))
        .accessibilityLabel(String(localized: "Sessions nach Status filtern", bundle: .main))
        .accessibilityValue("\(activityFilter.title), \(visibleCount) von \(activityCounts[.all, default: 0]) Sessions")
        .accessibilityIdentifier("workspace.status-filter")
        .cockpitPopover(isPresented: $showsActivityFilter, arrowEdge: .bottom) { activityOptions }
    }

    private var activityOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sessions nach Status filtern").font(.cockpitSignal(.headline)).foregroundStyle(CockpitSignal.paper)
            if projectLeadHeader != nil {
                Text("Der Projekt-Lead steht oben separat und zählt bei diesen Kacheln nicht mit.")
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Ausgewählte Status gelten gemeinsam (oder).")
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(SessionActivityFilter.allCases.filter { $0 != .all }) { filter in
                        Toggle(isOn: statusBinding(filter)) {
                            HStack {
                                Label(filter.title, systemImage: filter.symbol)
                                Spacer()
                                Text("\(activityCounts[filter, default: 0])").monospacedDigit()
                            }
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("workspace.status-filter.\(filter.rawValue)")
                    }
                }
            }.frame(maxHeight: 340)
            Divider()
            VStack(alignment: .leading, spacing: CockpitSpacing.small) {
                Button("Standard: Arbeit, Rückmeldung oder blockiert") { activityFilter = .standard }
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityIdentifier("workspace.status-filter.standard")
                HStack(spacing: CockpitSpacing.small) {
                    Button("Alle auswählen") { activityFilter = .all }
                        .accessibilityIdentifier("workspace.status-filter.all")
                    Button("Auswahl löschen") { activityFilter = SessionActivitySelection([]) }
                        .accessibilityIdentifier("workspace.status-filter.clear")
                }
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
        }.padding(CockpitSpacing.large).frame(minWidth: 300, maxWidth: 360)
    }

    private func statusBinding(_ filter: SessionActivityFilter) -> Binding<Bool> {
        Binding(get: { activityFilter.selected.contains(filter) }, set: { selected in
            if selected {
                activityFilter.selected.insert(filter)
            } else {
                activityFilter.selected.remove(filter)
            }
        })
    }

    private var metrics: some View {
        HStack(spacing: CockpitSpacing.small) {
            metric(
                value: visibleCount,
                title: String(localized: "sichtbar", bundle: .main),
                symbol: "rectangle.on.rectangle",
            )
            if closedCount > 0 {
                metric(
                    value: closedCount,
                    title: String(localized: "geschlossen", bundle: .main),
                    symbol: "rectangle.stack.badge.minus",
                )
            }
        }
    }

    private func metric(value: Int, title: String, symbol: String) -> some View {
        CockpitSignalBadge(AccessibilityPresentation.counter(value, title: title), systemImage: symbol)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(AccessibilityPresentation.counter(value, title: title))
            .accessibilityAddTraits(.isStaticText)
    }
}

/// "Neue Session" starts with the last settings; the menu opens the full selection.
struct NewSessionActions {
    let quick: () -> Void
    let custom: () -> Void
    let lastSettings: String?
}
