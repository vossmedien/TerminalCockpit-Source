import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import PersistenceAPI
import SwiftUI

struct ProjectSessionMenu: View {
    let currentName: String
    let currentProjectID: ProjectID
    let projects: [PersistedProject]
    let controller: WorkspaceSessionCatalogController
    let actions: ProjectSessionActions

    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
            if isPresented {
                actions.refreshCatalog()
            }
        } label: {
            HStack(spacing: 3) {
                Text(currentName).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
        }
        .buttonStyle(CockpitInlineButtonStyle())
        .cockpitPopover(isPresented: $isPresented, arrowEdge: .bottom) {
            ProjectScopedSessionPicker(
                currentProjectID: currentProjectID,
                projects: projects,
                controller: controller,
                actions: actions,
                dismiss: { isPresented = false },
            )
        }
        .help(String(localized: "Session dieses oder eines anderen Projekts öffnen", bundle: .main))
        .accessibilityLabel(String(localized: "Projektbezogene Session wechseln", bundle: .main))
        .accessibilityValue("\(currentName), \(projects.count) Projekte verfügbar")
        .accessibilityHint(String(
            localized: "Öffnet zuerst die Projektauswahl und danach dessen Sessions",
            bundle: .main,
        ))
    }
}

private struct ProjectScopedSessionPicker: View {
    let projects: [PersistedProject]
    let controller: WorkspaceSessionCatalogController
    let actions: ProjectSessionActions
    let dismiss: () -> Void

    @State private var selectedProjectID: ProjectID

    init(
        currentProjectID: ProjectID,
        projects: [PersistedProject],
        controller: WorkspaceSessionCatalogController,
        actions: ProjectSessionActions,
        dismiss: @escaping () -> Void,
    ) {
        self.projects = projects
        self.controller = controller
        self.actions = actions
        self.dismiss = dismiss
        _selectedProjectID = State(initialValue: currentProjectID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let scheduleAction = actions.scheduleAction {
                Button("Aktion für aktuelle Session planen", systemImage: "calendar.badge.plus") {
                    dismiss()
                    scheduleAction()
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .padding()
                Divider()
            }
            Picker(String(localized: "Projekt", bundle: .main), selection: $selectedProjectID) {
                ForEach(projects, id: \.id) {
                    Text($0.name).tag($0.id)
                }
            }
            .padding([.horizontal, .top], CockpitSpacing.medium)
            if let selectedProject {
                ProjectSessionPicker(
                    projectName: selectedProject.name,
                    entries: controller.entries(for: selectedProject.canonicalPath),
                    state: controller.state,
                    failures: controller.failures,
                    actions: actions.selecting(selectedProject),
                    dismiss: dismiss,
                )
            } else {
                CockpitSignalEmptyState(
                    String(localized: "Projekt nicht verfügbar", bundle: .main),
                    systemImage: "folder.badge.questionmark",
                    message: String(localized: "Wähle ein vorhandenes Projekt.", bundle: .main),
                )
                .frame(width: 560, height: 390)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Projekt und Session auswählen", bundle: .main))
    }

    private var selectedProject: PersistedProject? {
        projects.first { $0.id == selectedProjectID } ?? projects.first
    }
}
