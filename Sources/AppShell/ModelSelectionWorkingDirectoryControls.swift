import DesignSystem
import Foundation
import MacIntegration
import SwiftUI

extension ModelSelectionSheet {
    @ViewBuilder
    var workingDirectoryControls: some View {
        // A chat's folder is made when it starts, in the app's own data.
        if !request.isExistingSession, !request.isNewChat {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "Startverzeichnis", bundle: .main)).font(.headline)
                HStack(spacing: 8) {
                    Label(workingDirectoryDisplayPath, systemImage: "folder")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(workingDirectoryPath)
                        .accessibilityLabel("Startverzeichnis \(workingDirectoryDisplayPath)")
                    Button(String(localized: "Auswählen …", bundle: .main)) {
                        Task { await chooseWorkingDirectory() }
                    }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    Button("Projektstamm") {
                        selectProjectRoot()
                    }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .disabled(isProjectRootSelected)
                }
                if recentWorkingDirectories.count > 1 {
                    Menu(String(localized: "Zuletzt in diesem Projekt verwendet", bundle: .main)) {
                        ForEach(recentWorkingDirectories, id: \.self) { path in
                            Button(displayPath(path)) {
                                workingDirectoryPath = path
                                workingDirectoryMessage = nil
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                }
                if let workingDirectoryMessage {
                    Label(workingDirectoryMessage, systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(workingDirectoryIsValid ? CockpitSignal.secondary : CockpitSignal.actionText)
                } else {
                    Text(String(localized: "Die Session startet in diesem Ordner.", bundle: .main))
                        .font(.callout)
                        .foregroundStyle(CockpitSignal.secondary)
                }
                WorktreeChoice(isOn: $usesWorktree, name: $worktreeName, suggested: request.suggestsWorktree)
            }
        }
    }

    var workingDirectoryIsValid: Bool {
        let directory = SessionWorkingDirectoryPath.standardizedURL(workingDirectoryPath)
        let root = SessionWorkingDirectoryPath.standardizedURL(projectRootPath)
        return SessionWorkingDirectoryPath.lexicallyContains(directory, in: root)
    }

    var workingDirectoryDisplayPath: String {
        displayPath(workingDirectoryPath)
    }

    var recentWorkingDirectories: [String] {
        request.recentWorkingDirectories.filter { path in
            let directory = SessionWorkingDirectoryPath.standardizedURL(path)
            let root = SessionWorkingDirectoryPath.standardizedURL(projectRootPath)
            return SessionWorkingDirectoryPath.lexicallyContains(directory, in: root)
        }
    }

    var isProjectRootSelected: Bool {
        SessionWorkingDirectoryPath.standardizedURL(workingDirectoryPath).path
            == SessionWorkingDirectoryPath.standardizedURL(projectRootPath).path
    }

    var externalDirectoryBinding: Binding<Bool> {
        Binding(
            get: { pendingExternalDirectory != nil },
            set: {
                if !$0 {
                    pendingExternalDirectory = nil
                }
            },
        )
    }

    func chooseWorkingDirectory() async {
        let current = SessionWorkingDirectoryPath.canonicalURL(workingDirectoryPath)
        let root = SessionWorkingDirectoryPath.canonicalURL(projectRootPath)
        guard let selected = await ProjectPicker().chooseFolder(
            title: String(localized: "Startverzeichnis für die neue Session auswählen", bundle: .main),
            initialURL: current,
        ) else { return }
        let canonical = SessionWorkingDirectoryPath.canonical(selected)
        guard SessionWorkingDirectoryPath.contains(canonical, in: root) else {
            pendingExternalDirectory = canonical
            return
        }
        workingDirectoryPath = canonical.path
        workingDirectoryMessage = nil
    }

    func register(_ directory: URL) async {
        isRegisteringExternalProject = true
        defer { isRegisteringExternalProject = false }
        guard let project = await registerExternalProject(directory) else {
            workingDirectoryMessage = String(
                localized: "Der externe Ordner konnte nicht als Projekt hinzugefügt werden.",
                bundle: .main,
            )
            return
        }
        projectRootPath = project.canonicalPath
        workingDirectoryPath = SessionWorkingDirectoryPath.canonical(directory).path
        permissions = project.defaultPermissions
        memory = .disabled
        pendingExternalDirectory = nil
        workingDirectoryMessage = String(
            localized: "Der Ordner wurde ausdrücklich als neues Projekt hinzugefügt.",
            bundle: .main,
        )
    }

    func selectProjectRoot() {
        workingDirectoryPath = SessionWorkingDirectoryPath.canonicalURL(projectRootPath).path
        workingDirectoryMessage = nil
    }

    func displayPath(_ path: String) -> String {
        SessionWorkingDirectoryPath.relativeDisplayPath(path, projectRoot: projectRootPath)
            ?? SessionWorkingDirectoryPath.standardizedURL(path).lastPathComponent
    }
}
