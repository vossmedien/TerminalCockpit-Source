import CoreDomain
import DesignSystem
import Foundation
import PersistenceAPI
import SwiftUI

struct ProjectDialogsModifier: ViewModifier {
    @Binding var editedProject: PersistedProject?
    @Binding var pendingRemoval: PersistedProject?
    let chooseFolder: @MainActor () async -> URL?
    let update: @MainActor (PersistedProject, String, String?, Int, SessionPermissionConfiguration, URL?) -> Void
    let remove: (PersistedProject) -> Void
    let removalImpact: (PersistedProject) -> ProjectRemovalImpact

    func body(content: Content) -> some View {
        content
            .cockpitSheet(isPresented: editorPresentation) {
                if let editedProject {
                    let save: @MainActor (String, String?, Int, SessionPermissionConfiguration, URL?) -> Void = {
                        update(editedProject, $0, $1, $2, $3, $4)
                    }
                    ProjectEditorSheet(
                        project: editedProject, chooseFolder: chooseFolder, save: save,
                    )
                }
            }
            .confirmationDialog(
                String(localized: "Projekt aus Cockpit entfernen?", bundle: .main),
                isPresented: removalPresentation,
                presenting: pendingRemoval,
            ) { project in
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { pendingRemoval = nil }
                Button(removalImpact(project).buttonTitle, role: .destructive) { remove(project) }
            } message: { project in
                Text(removalImpact(project).message(projectName: project.name))
            }
    }

    private var editorPresentation: Binding<Bool> {
        Binding(
            get: { editedProject != nil },
            set: {
                if !$0 {
                    editedProject = nil
                }
            },
        )
    }

    private var removalPresentation: Binding<Bool> {
        Binding(
            get: { pendingRemoval != nil },
            set: {
                if !$0 {
                    pendingRemoval = nil
                }
            },
        )
    }
}

struct ProjectRemovalImpact: Equatable {
    let sessionCount: Int
    let runningProcessCount: Int

    var buttonTitle: String {
        runningProcessCount == 0 ? String(localized: "Projekt entfernen", bundle: .main) : String(
            localized: "Prozesse beenden und entfernen",
            bundle: .main,
        )
    }

    func message(projectName: String) -> String {
        let sessionText = sessionCount == 1
            ? String(localized: "eine Sessionreferenz", bundle: .main)
            : String(localized: "\(sessionCount) Sessionreferenzen", bundle: .main)
        let processText = runningProcessCount == 1
            ? String(localized: "Ein laufender lokaler Prozess wird ausdrücklich beendet.", bundle: .main)
            : String(
                localized: "\(runningProcessCount) laufende lokale Prozesse werden ausdrücklich beendet.",
                bundle: .main,
            )
        let runningNotice = runningProcessCount == 0 ? String(
            localized: "Es läuft kein lokaler Prozess.",
            bundle: .main,
        ) : processText
        return String(
            localized: """
            \(projectName) und \(sessionText) werden aus Terminal Cockpit entfernt. \(runningNotice) \
            Codex-Threads und Projektordner bleiben unverändert.
            """,
            bundle: .main,
        )
    }
}
