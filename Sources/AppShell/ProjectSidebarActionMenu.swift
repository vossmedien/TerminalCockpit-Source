import DesignSystem
import Foundation
import PersistenceAPI
import SwiftUI

struct ProjectSidebarActionMenu: View {
    let project: PersistedProject
    let isReachable: Bool
    let actions: ProjectSidebarActions

    var body: some View {
        Menu {
            ProjectSidebarActionItems(
                project: project,
                isReachable: isReachable,
                actions: actions,
            )
        } label: {
            Label("Projektaktionen", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.button)
        .buttonStyle(CockpitRowButtonStyle())
        .foregroundStyle(CockpitSignal.secondary)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Projekt bearbeiten, öffnen oder aus dem Cockpit entfernen", bundle: .main))
        .accessibilityLabel("Aktionen für Projekt \(project.name)")
    }
}

struct ProjectSidebarActionItems: View {
    let project: PersistedProject
    let isReachable: Bool
    let actions: ProjectSidebarActions
    @Environment(\.scopeStop) private var scopeStop

    var body: some View {
        let organizer = CockpitSidebarOrganizer.shared
        let pinned = organizer.isFavorite(project.id)
        Button(
            pinned ? String(localized: "Nicht mehr anheften", bundle: .main)
                : String(localized: "In Favoriten anheften", bundle: .main),
            systemImage: pinned ? "pin.slash" : "pin",
        ) { organizer.toggleFavorite(project.id) }
        Divider()
        Button("Im Finder zeigen", systemImage: "finder") { actions.reveal(project) }
            .disabled(!isReachable)
        Button(String(localized: "In IDE öffnen", bundle: .main), systemImage: "hammer") { actions.openInIDE(project) }
            .disabled(!isReachable)
        Button(String(localized: "Bevorzugte IDE auswählen …", bundle: .main), systemImage: "app.badge") {
            actions.chooseIDE()
        }
        Divider()
        if CockpitScopeStopLatch.shared.isStopped(project: project.id) {
            Button(String(localized: "Fortsetzen", bundle: .main), systemImage: "lock.open") {
                scopeStop.resume(.project(project.id))
            }
        } else {
            Button(String(localized: "Projekt stoppen …", bundle: .main), systemImage: "stop.fill") {
                scopeStop.request(.project(project.id), project.name)
            }
        }
        Divider()
        // Customer projects never reach free external models (ADR 0039); read when the menu opens.
        Toggle(
            String(localized: "Kundenprojekt", bundle: .main),
            isOn: Binding(
                get: { CockpitCustomerProjects.isCustomer(project) },
                set: { CockpitCustomerProjects.set($0, for: project) },
            ),
        )
        Button("Details bearbeiten …", systemImage: "pencil") { actions.edit(project) }
        Button(
            String(localized: "Ordner neu zuweisen …", bundle: .main),
            systemImage: "arrow.trianglehead.2.clockwise.rotate.90",
        ) {
            actions.repair(project)
        }
        Divider()
        Button(
            String(localized: "Aus Cockpit entfernen …", bundle: .main),
            systemImage: "minus.circle",
            role: .destructive,
        ) {
            actions.remove(project)
        }
    }
}
