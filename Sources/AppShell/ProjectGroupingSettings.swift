import SwiftUI

/// How the sidebar groups projects: by their folders below a projects root, or only by the group
/// set on each project.
struct ProjectGroupingSettings: View {
    @AppStorage(ProjectFolderCategory.enabledKey) private var groupsByFolders = true
    @AppStorage(ProjectFolderCategory.rootKey) private var projectsRoot = ""

    var body: some View {
        Section(String(localized: "Projektgruppen in der Sidebar", bundle: .main)) {
            Toggle(String(localized: "Nach Ordnerstruktur gruppieren", bundle: .main), isOn: $groupsByFolders)
            TextField(
                String(localized: "Projekt-Stammordner", bundle: .main),
                text: $projectsRoot,
                prompt: Text(String(localized: "automatisch: gemeinsamer Oberordner", bundle: .main)),
            )
            .disabled(!groupsByFolders)
            Text(String(
                localized: """
                Die erste Ordnerebene unter dem Stammordner wird zur Gruppe, die Ebene darunter zum \
                Bereich. Eine im Projekt eingetragene Gruppe hat immer Vorrang.
                """,
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
        }
    }
}
