import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// The link to the web dashboard first (overview, ticket board, tasks, completions and activity live
/// there, ADR 0064), then the native entrances: sessions, the history (⌘Y, registered in the root layout)
/// and the agents; agent execution, coordination and decisions share one workspace.
struct CockpitSidebarNavigation: View {
    let mode: SidebarPresentationMode
    @Binding var destination: SidebarDestination
    @Binding var showsOrchestration: Bool
    @Binding var showsJev: Bool
    let orchestrationAvailable: Bool
    let orchestrationActivity: SidebarActivityIndicator.State
    @AppStorage(LeitstandSetting.relayKey) private var relay = ""

    var body: some View {
        let hasDashboard = LeitstandSetting.relayURL(relay) != nil
        VStack(spacing: 4) {
            row(
                title: String(localized: "Dashboard öffnen", bundle: .main), symbol: "arrow.up.forward.square",
                selected: false, action: LeitstandSetting.openDashboard,
                help: hasDashboard ? nil : LeitstandSetting.missingDashboardHint,
            )
            .disabled(!hasDashboard)
            .accessibilityIdentifier("sidebar.dashboard")
            row(
                title: "Sessions", symbol: "square.grid.2x2", selected: isSessions,
                action: { destination = .allProjects },
            )
            row(
                title: String(localized: "Verlauf", bundle: .main), symbol: "clock.arrow.circlepath",
                selected: isWorkspace && destination == .history, action: { destination = .history },
                help: String(localized: "Verlauf (⌘Y)", bundle: .main),
            )
            .accessibilityIdentifier("sidebar.history")
            row(
                title: "Agenten", symbol: "brain.head.profile", selected: isAgents,
                action: { destination = .agents }, indicator: orchestrationActivity,
            )
        }
    }

    private var isWorkspace: Bool {
        !showsOrchestration && !showsJev
    }

    private var isSessions: Bool {
        isWorkspace && destination != .agents && destination != .history
    }

    private var isAgents: Bool {
        showsOrchestration || showsJev || destination == .agents
    }

    private func row(
        title: String, symbol: String, selected: Bool, action: @escaping () -> Void,
        indicator: SidebarActivityIndicator.State = .none, help: String? = nil,
    ) -> some View {
        Button(action: action) {
            HStack(spacing: CockpitSpacing.medium) {
                Image(systemName: symbol).frame(width: 18)
                    .overlay(alignment: .topTrailing) { SidebarActivityIndicator(state: indicator) }
                if mode == .expanded {
                    Text(title).fontWeight(selected ? .semibold : .regular).lineLimit(1); Spacer(minLength: 0)
                }
            }
            .foregroundStyle(CockpitSignal.paper)
            .frame(maxWidth: .infinity, minHeight: CockpitLayout.minimumInteractiveSize, alignment: .leading)
            .padding(.horizontal, CockpitSpacing.small).contentShape(.rect)
        }
        .buttonStyle(CockpitRowButtonStyle(showsHover: false))
        .cockpitRowHoverSurface().cockpitSignalSelection(selected)
        .help(help ?? title).accessibilityLabel(title).accessibilityHint(help ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
