import CoreDomain
import Foundation
import PersistenceAPI

public enum AddProjectResult: Equatable, Sendable {
    case added(PersistedProject)
    case existing(PersistedProject)
}

public actor ProjectCatalog {
    private let persistence: any AppPersistence
    private let resolver: any ProjectLocationResolving

    public init(
        persistence: any AppPersistence,
        resolver: any ProjectLocationResolving,
    ) {
        self.persistence = persistence
        self.resolver = resolver
    }

    public func projects() async throws -> [PersistedProject] {
        try await persistence.loadWorkspace().projects.sorted(by: Self.sortProjects)
    }

    public func addFolder(
        _ selectedURL: URL, requiresExactRoot: Bool = false,
        authorize: (@Sendable () throws -> Void)? = nil,
        authorizeAsync: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> AddProjectResult {
        try authorize?()
        let location = try resolver.resolve(selectedURL)
        if requiresExactRoot, location.rootURL != location.selectedURL {
            throw ProjectDirectoryCreationError.nestedRepository
        }
        return try await SessionProjectMoveWorkspaceMutation.shared.withMutation {
            var workspace = try await persistence.loadWorkspace()
            if let existing = workspace.projects.first(where: { $0.canonicalPath == location.rootURL.path }) {
                return .existing(existing)
            }
            let project = PersistedProject(
                id: ProjectID(),
                name: location.displayName,
                canonicalPath: location.rootURL.path,
                sortOrder: (workspace.projects.map(\.sortOrder).max() ?? -1) + 1,
                lastOpenedAt: Date(),
            )
            try await authorizeAsync?()
            try Task.checkCancellation()
            try authorize?()
            if let authorize {
                let saved = try await persistence.registerProject(project, authorize: authorize)
                return saved.id == project.id ? .added(saved) : .existing(saved)
            }
            workspace.projects.append(project)
            try await persistence.replaceWorkspace(workspace)
            return .added(project)
        }
    }

    /// The hidden container of project-independent chats at the app's own folder (ADR 0026),
    /// added once without the folder resolver, which would look for a repository above it.
    @discardableResult
    public func ensureChatContainer(at root: URL, name: String = "Chats") async throws -> PersistedProject {
        try await SessionProjectMoveWorkspaceMutation.shared.withMutation {
            var workspace = try await persistence.loadWorkspace()
            if let existing = workspace.projects.first(where: { $0.kind == .chats }) {
                return existing
            }
            let path = root.standardizedFileURL.path
            if let index = workspace.projects.firstIndex(where: { $0.canonicalPath == path }) {
                // The folder was registered by hand before: it becomes the container.
                workspace.projects[index].kind = .chats
                try await persistence.replaceWorkspace(workspace)
                return workspace.projects[index]
            }
            let container = PersistedProject(
                id: ProjectID(), name: name, canonicalPath: path,
                sortOrder: (workspace.projects.map(\.sortOrder).max() ?? -1) + 1, defaultPermissions: .safeDefault,
                kind: .chats,
            )
            workspace.projects.append(container)
            try await persistence.replaceWorkspace(workspace)
            return container
        }
    }

    /// Renames a project and, when `canonicalPath` names the moved folder, follows the relocation.
    /// Name, path and every session reference under the old path are written as one workspace
    /// snapshot, so no reader sees a half-moved project. Running processes keep their working
    /// directory until their next start; only the stored references change.
    @discardableResult
    public func update(
        _ projectID: ProjectID,
        name: String,
        groupName: String?,
        sortOrder: Int,
        defaultPermissions: SessionPermissionConfiguration,
        canonicalPath: URL? = nil,
    ) async throws -> ProjectUpdateOutcome {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw ProjectCatalogError.emptyName }
        let relocation = try canonicalPath.map(ProjectRelocation.init(directory:))
        return try await SessionProjectMoveWorkspaceMutation.shared.withMutation {
            var workspace = try await persistence.loadWorkspace()
            guard let index = workspace.projects.firstIndex(where: { $0.id == projectID }) else {
                throw ProjectCatalogError.notFound
            }
            var counts = ProjectPathRewrite.Counts()
            if let relocation {
                // The chats container belongs to the app; only the user's projects move.
                guard workspace.projects[index].kind == .project else { throw ProjectCatalogError.notRelocatable }
                let previousPath = workspace.projects[index].canonicalPath
                // The same folder in another spelling (APFS is case-insensitive) is no move at all.
                if !ProjectPathRewrite.samePath(previousPath, relocation.path) {
                    let duplicate = workspace.projects.contains {
                        $0.id != projectID && ProjectPathRewrite.samePath($0.canonicalPath, relocation.path)
                    }
                    guard !duplicate else { throw ProjectCatalogError.duplicatePath }
                    counts = ProjectPathRewrite.apply(
                        to: &workspace, projectID: projectID, from: previousPath, to: relocation.path,
                    )
                    workspace.projects[index].canonicalPath = relocation.path
                }
            }
            workspace.projects[index].name = trimmedName
            let trimmedGroup = groupName?.trimmingCharacters(in: .whitespacesAndNewlines)
            workspace.projects[index].groupName = trimmedGroup?.isEmpty == true ? nil : trimmedGroup
            workspace.projects[index].sortOrder = sortOrder
            workspace.projects[index].defaultPermissions = defaultPermissions
            try await persistence.replaceWorkspace(workspace)
            return ProjectUpdateOutcome(
                project: workspace.projects[index],
                rewrittenSessionReferences: counts.sessionReferences,
                rewrittenWorktrees: counts.worktrees,
            )
        }
    }

    public func remove(_ projectID: ProjectID) async throws {
        try await SessionProjectMoveWorkspaceMutation.shared.withMutation {
            var workspace = try await persistence.loadWorkspace()
            workspace.projects.removeAll { $0.id == projectID }
            workspace.sessions.removeAll { $0.projectID == projectID }
            workspace.tiles.removeAll { $0.projectID == projectID }
            try await persistence.replaceWorkspace(workspace)
        }
    }

    public func repair(_ projectID: ProjectID, with selectedURL: URL) async throws {
        let location = try resolver.resolve(selectedURL)
        try await SessionProjectMoveWorkspaceMutation.shared.withMutation {
            var workspace = try await persistence.loadWorkspace()
            guard let index = workspace.projects.firstIndex(where: { $0.id == projectID }) else {
                throw ProjectCatalogError.notFound
            }
            let duplicate = workspace.projects.contains {
                $0.id != projectID && $0.canonicalPath == location.rootURL.path
            }
            guard !duplicate else { throw ProjectCatalogError.duplicatePath }
            workspace.projects[index].canonicalPath = location.rootURL.path
            workspace.projects[index].lastOpenedAt = Date()
            try await persistence.replaceWorkspace(workspace)
        }
    }

    private static func sortProjects(_ lhs: PersistedProject, _ rhs: PersistedProject) -> Bool {
        if lhs.sortOrder != rhs.sortOrder {
            return lhs.sortOrder < rhs.sortOrder
        }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
}

public enum ProjectCatalogError: Error, Equatable, Sendable {
    case duplicatePath
    case emptyName
    case notFound
    case notRelocatable
}
