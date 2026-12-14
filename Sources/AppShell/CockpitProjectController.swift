import CoreDomain
import Foundation
import MacIntegration
import Observation
import PersistenceAPI
import ProjectFeature

@MainActor
@Observable
final class CockpitProjectController {
    private let catalog: ProjectCatalog?
    private let picker = ProjectPicker()
    private let opener = ProjectExternalOpener()

    /// Every project row, the hidden chats container included: lookups by ID or path need it.
    private(set) var projects: [PersistedProject] = [] {
        didSet {
            projectsRevision &+= 1
            listed = projects.filter { $0.kind == .project }
        }
    }

    /// `listedProjects`, filtered once per change: per-session walks filtered all rows for every
    /// session (1711 sample: ~8 ms per iPhone snapshot).
    @ObservationIgnored private var listed: [PersistedProject] = []

    /// Counts changes of `projects`, for memos that derive from them.
    @ObservationIgnored private(set) var projectsRevision = 0
    private var reachableProjectIDs = Set<ProjectID>()
    private(set) var isLoading = false
    /// True only after a successful load: an empty or failed list is not knowledge about projects.
    private(set) var didLoadProjects = false
    var notice: ProjectNotice?

    init(persistence: (any AppPersistence)?) {
        catalog = persistence.map {
            ProjectCatalog(persistence: $0, resolver: ProjectLocationResolver())
        }
    }

    func load() async {
        guard let catalog else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            try await reloadProjects(from: catalog)
        } catch {
            present(error)
        }
    }

    /// The user's projects, as lists, pickers and the coordinator's inventory show them.
    var listedProjects: [PersistedProject] {
        _ = projects // the observation the filter made
        return listed
    }

    /// The container of the project-independent chats (ADR 0026), once registered. Kept with
    /// `projects` (its only writer is `reloadProjects`): every session walk asked for it per tile
    /// and searched all projects each time (sample of build 1603: ~3.5 % of the main thread).
    private(set) var chatContainer: PersistedProject?

    func ensureChatContainer(at root: URL, name: String) async {
        guard let catalog else { return }
        do {
            try await catalog.ensureChatContainer(at: root, name: name)
            try await reloadProjects(from: catalog)
        } catch {
            present(error)
        }
    }

    func chooseAndAddFolder() async -> ProjectNotice? {
        guard let url = await picker.chooseFolder() else { return nil }
        return await addFolder(url)
    }

    func addDroppedFolders(_ urls: [URL]) async -> ProjectNotice? {
        var latestNotice: ProjectNotice?
        for url in urls {
            latestNotice = await addFolder(url) ?? latestNotice
        }
        return latestNotice
    }

    func addSessionProject(_ url: URL) async -> PersistedProject? {
        guard let catalog else { return nil }
        do {
            let project: PersistedProject
            switch try await catalog.addFolder(url) {
            case .added:
                try await reloadProjects(from: catalog)
                let target = url.standardizedFileURL.resolvingSymlinksInPath().path
                guard let added = projects.first(where: {
                    URL(fileURLWithPath: $0.canonicalPath, isDirectory: true)
                        .standardizedFileURL
                        .resolvingSymlinksInPath()
                        .path == target
                }) else { return nil }
                project = added
            case let .existing(existing):
                project = existing
            }
            return project
        } catch {
            present(error)
            return nil
        }
    }

    /// Propagates persistence/reload failures so an unsaved project cannot be reported as created.
    func registerOrchestratorProject(
        at url: URL, authorize: (@Sendable () throws -> Void)? = nil,
        authorizeAsync: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> PersistedProject {
        guard let catalog else { throw ProjectRegistrationError.unavailable }
        let result = try await catalog.addFolder(
            url, requiresExactRoot: true, authorize: authorize, authorizeAsync: authorizeAsync,
        )
        try await reloadProjects(from: catalog)
        switch result {
        case let .added(project), let .existing(project):
            guard let saved = projects.first(where: { $0.id == project.id }) else {
                throw ProjectRegistrationError.unavailable
            }
            return saved
        }
    }

    func update(
        _ project: PersistedProject,
        name: String,
        group: String?,
        order: Int,
        defaultPermissions: SessionPermissionConfiguration,
        newFolder: URL? = nil,
    ) async {
        do {
            try await applyUpdate(
                project, name: name, group: group, order: order,
                defaultPermissions: defaultPermissions, newFolder: newFolder,
            )
        } catch {
            present(error)
        }
    }

    /// The one path both the project sheet and the MCP control use: no second update logic.
    @discardableResult
    func applyUpdate(
        _ project: PersistedProject,
        name: String,
        group: String?,
        order: Int,
        defaultPermissions: SessionPermissionConfiguration,
        newFolder: URL? = nil,
    ) async throws -> ProjectUpdateOutcome {
        guard let catalog else { throw ProjectRegistrationError.unavailable }
        let outcome = try await catalog.update(
            project.id,
            name: name,
            groupName: group,
            sortOrder: order,
            defaultPermissions: defaultPermissions,
            canonicalPath: newFolder,
        )
        try await reloadProjects(from: catalog)
        return outcome
    }

    func remove(_ project: PersistedProject) async -> Bool {
        guard let catalog else { return false }
        do {
            try await catalog.remove(project.id)
            try await reloadProjects(from: catalog)
            return true
        } catch {
            present(error)
            return false
        }
    }

    /// Folder picker for a project the user moved outside the app; it never creates a folder.
    func chooseFolderToRelocate(_ project: PersistedProject) async -> URL? {
        await picker.chooseFolder(
            title: String(localized: "Neuen Ordner für \(project.name) auswählen", bundle: .main),
            initialURL: projectURL(project).deletingLastPathComponent(),
        )
    }

    func repair(_ project: PersistedProject) async {
        guard let catalog,
              let url = await picker.chooseFolder(
                  title: String(localized: "Neuen Ordner für \(project.name) auswählen", bundle: .main),
                  initialURL: projectURL(project).deletingLastPathComponent(),
              ) else { return }
        do {
            try await catalog.repair(project.id, with: url)
            try await reloadProjects(from: catalog)
        } catch {
            present(error)
        }
    }

    func reveal(_ project: PersistedProject) {
        opener.revealInFinder(projectURL(project))
    }

    func openInIDE(_ project: PersistedProject, applicationPath: String) async -> String? {
        var applicationURL = applicationPath.isEmpty ? nil : URL(filePath: applicationPath)
        if applicationURL == nil {
            applicationURL = await picker.chooseApplication()
        }
        guard let applicationURL else { return nil }
        do {
            try await opener.open(projectURL(project), in: applicationURL)
            return applicationURL.path
        } catch {
            present(error)
            return nil
        }
    }

    func chooseIDE(currentPath: String) async -> String? {
        let currentURL = currentPath.isEmpty ? nil : URL(filePath: currentPath)
        return await picker.chooseApplication(initialURL: currentURL)?.path
    }

    func isReachable(_ project: PersistedProject) -> Bool {
        reachableProjectIDs.contains(project.id)
    }
}

private extension CockpitProjectController {
    func addFolder(_ url: URL) async -> ProjectNotice? {
        guard let catalog else { return nil }
        do {
            switch try await catalog.addFolder(url) {
            case .added:
                try await reloadProjects(from: catalog)
                return nil
            case let .existing(project):
                let duplicateNotice = ProjectNotice(
                    title: String(localized: "Projekt bereits vorhanden", bundle: .main),
                    message: String(
                        localized: "\(project.name) verwendet bereits diesen kanonischen Ordner.",
                        bundle: .main,
                    ),
                )
                notice = duplicateNotice
                return duplicateNotice
            }
        } catch {
            present(error)
            return notice
        }
    }

    func projectURL(_ project: PersistedProject) -> URL {
        URL(filePath: project.canonicalPath, directoryHint: .isDirectory)
    }

    func reloadProjects(from catalog: ProjectCatalog) async throws {
        let loadedProjects = try await catalog.projects()
        let reachableIDs = await ProjectReachability.reachableIDs(in: loadedProjects)
        projects = loadedProjects
        chatContainer = loadedProjects.first { $0.kind == .chats }
        reachableProjectIDs = reachableIDs
        didLoadProjects = true
    }

    func present(_ error: Error) {
        notice = ProjectNotice(
            title: String(localized: "Projekt konnte nicht verarbeitet werden", bundle: .main),
            message: message(for: error),
        )
    }
}

enum ProjectRegistrationError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        String(localized: "Der Projektkatalog ist noch nicht verfügbar.", bundle: .main)
    }
}
