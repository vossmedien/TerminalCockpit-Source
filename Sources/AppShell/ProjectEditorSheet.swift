import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import PersistenceAPI
import ProjectFeature
import SwiftUI

struct ProjectEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var group: String
    @State private var order: Int
    @State private var permissions: SessionPermissionConfiguration
    @State private var acknowledgesFullAccess = false
    @State private var newFolder: URL?
    @State private var folderError: String?
    @State private var isChoosingFolder = false
    let project: PersistedProject
    let chooseFolder: @MainActor () async -> URL?
    let save: @MainActor (String, String?, Int, SessionPermissionConfiguration, URL?) -> Void

    init(
        project: PersistedProject,
        chooseFolder: @escaping @MainActor () async -> URL?,
        save: @escaping @MainActor (String, String?, Int, SessionPermissionConfiguration, URL?) -> Void,
    ) {
        self.project = project
        self.chooseFolder = chooseFolder
        self.save = save
        _name = State(initialValue: project.name)
        _group = State(initialValue: project.groupName ?? "")
        _order = State(initialValue: project.sortOrder)
        _permissions = State(initialValue: project.defaultPermissions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.large) {
            VStack(alignment: .leading, spacing: CockpitSpacing.small) {
                Text(String(localized: "Projekt bearbeiten", bundle: .main)).font(.cockpitSignal(.title2))
                Text(newFolder?.path ?? project.canonicalPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(CockpitSignal.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                if project.kind == .project {
                    Button(String(localized: "Ordner ändern…", bundle: .main)) {
                        chooseNewFolder()
                    }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .disabled(isChoosingFolder)
                    Text(String(localized: """
                    Der neue Ordner muss bereits existieren, wenn das Projekt dorthin verschoben wurde. \
                    Laufende Prozesse behalten ihren bisherigen Arbeitsordner bis zum nächsten Start.
                    """, bundle: .main))
                        .font(.caption)
                        .foregroundStyle(CockpitSignal.secondary)
                    if let folderError {
                        Text(folderError).font(.caption).foregroundStyle(CockpitSignal.role(.error))
                    }
                }
            }
            Form {
                TextField("Name", text: $name)
                LabeledContent(String(localized: "Bereich", bundle: .main)) {
                    TextField("Optional", text: $group)
                        .frame(minWidth: 140, maxWidth: .infinity)
                }
                Text("Bereiche gliedern die Projektliste erst, wenn mehrere Bereiche vorhanden sind.")
                    .font(.caption)
                    .foregroundStyle(CockpitSignal.secondary)
                Stepper("Sortierung: \(order)", value: $order, in: 0 ... 999)
                Section(String(localized: "Vorgabe für neue Sessions", bundle: .main)) {
                    PermissionConfigurationPicker(
                        permissions: $permissions,
                        acknowledgesFullAccess: $acknowledgesFullAccess,
                    )
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            HStack {
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { dismiss() }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Sichern", bundle: .main)) {
                    save(name, group.isEmpty ? nil : group, order, permissions, newFolder)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(CockpitSignalActionButtonStyle())
                .disabled(
                    name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || !permissions.canApply(explicitlyAcknowledged: acknowledgesFullAccess),
                )
            }
        }
        .padding(CockpitSpacing.large)
        .cockpitResizableSheet(minWidth: 440, idealWidth: 540, minHeight: 400, idealHeight: 540)
        .accessibilityElement(children: .contain)
    }

    private func chooseNewFolder() {
        isChoosingFolder = true
        folderError = nil
        Task {
            let folder = await chooseFolder()
            isChoosingFolder = false
            guard let folder else { return }
            do {
                // The same domain check the catalog runs; a wrong folder fails here, before saving.
                let relocation = try ProjectRelocation(directory: folder)
                guard relocation.path != project.canonicalPath else { return }
                newFolder = URL(filePath: relocation.path, directoryHint: .isDirectory)
            } catch {
                folderError = errorMessage(error)
            }
        }
    }

    private func errorMessage(_ error: any Error) -> String {
        switch error {
        case ProjectRelocationError.missing:
            String(localized: "Der neue Ordner wurde nicht gefunden.", bundle: .main)
        case ProjectRelocationError.notDirectory:
            String(localized: "Der neue Pfad ist kein Ordner.", bundle: .main)
        case ProjectRelocationError.unreadable:
            String(localized: "Der neue Ordner ist nicht lesbar. Prüfe die macOS-Zugriffsrechte.", bundle: .main)
        default:
            String(localized: "Dieser Ordner kann nicht als Projekt verwendet werden.", bundle: .main)
        }
    }
}
