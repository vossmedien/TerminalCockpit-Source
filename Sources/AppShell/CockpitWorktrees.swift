import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SwiftUI

/// Worktrees the Cockpit created for parallel sessions, remembered with their project because
/// they live next to the project folder, not inside it.
@MainActor
enum CockpitWorktrees {
    static let key = "cockpit.projects.worktrees"

    static func remember(_ path: String, projectID: ProjectID, defaults: UserDefaults = .cockpit) {
        var stored = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        stored[URL(fileURLWithPath: path).standardizedFileURL.path] = projectID.rawValue.uuidString
        defaults.set(stored, forKey: key)
        CockpitWorktreeResolution.invalidate()
    }

    static func projectID(containing path: String, defaults: UserDefaults = .cockpit) -> ProjectID? {
        registration(containing: path, defaults: defaults)?.projectID
    }

    /// Registrations whose project is gone, or whose folder is provably gone. A worktree on a volume
    /// that is not mounted yet is not missing: it stays until its volume is mounted, its project root
    /// is reachable and the folder is still absent. Which of the paths exist is read off the main
    /// thread (`ProjectReachability`) and handed in; without that evidence nothing is retired. With
    /// `probed`, a registration whose path was not among the probed ones (added meanwhile) stays.
    @discardableResult
    static func retain(
        projects: Set<ProjectID>, projectRoots: [ProjectID: String] = [:], defaults: UserDefaults = .cockpit,
        existing: Set<String> = [], probed: Set<String>? = nil,
    ) -> Int {
        let stored = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        let kept = stored.filter { path, owner in
            guard let id = UUID(uuidString: owner) else { return false }
            let projectID = ProjectID(rawValue: id)
            guard projects.contains(projectID) else { return false }
            if existing.contains(path) || probed.map({ !$0.contains(path) }) == true {
                return true
            }
            guard existing.contains(volumeRoot(of: path)) else { return true }
            guard let root = projectRoots[projectID], existing.contains(root) else { return true }
            return false
        }
        guard kept.count != stored.count else { return 0 }
        defaults.set(kept, forKey: key)
        CockpitWorktreeResolution.invalidate()
        return stored.count - kept.count
    }

    /// The paths whose existence decides a registration: the worktree, its volume root and the
    /// project root. Stat them off the main thread and hand the result to `retain`.
    static func probePaths(
        projectRoots: [ProjectID: String] = [:], defaults: UserDefaults = .cockpit,
    ) -> Set<String> {
        let stored = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        var paths = Set<String>()
        for (path, owner) in stored {
            guard let id = UUID(uuidString: owner) else { continue }
            paths.insert(path)
            paths.insert(volumeRoot(of: path))
            if let root = projectRoots[ProjectID(rawValue: id)] {
                paths.insert(root)
            }
        }
        return paths
    }

    /// `/Volumes/<Name>` for an external worktree, `/` for one on the start volume.
    static func volumeRoot(of path: String) -> String {
        let prefix = "/Volumes/"
        guard path.hasPrefix(prefix) else { return "/" }
        guard let name = path.dropFirst(prefix.count).split(separator: "/").first else { return "/Volumes" }
        return prefix + name
    }

    /// Compare both kinds of registered roots: a sibling worktree outranks its unrelated ancestor.
    static func project(
        containing directory: URL, projects: [PersistedProject], defaults: UserDefaults = .cockpit,
    ) -> PersistedProject? {
        CockpitWorktreeResolution.owner(of: directory, projects: projects, defaults: defaults) {
            resolveProject(containing: directory, projects: projects, defaults: defaults)
        }
    }

    private static func resolveProject(
        containing directory: URL, projects: [PersistedProject], defaults: UserDefaults,
    ) -> PersistedProject? {
        let canonical = SessionWorkingDirectoryPath.mostSpecificProject(containing: directory, projects: projects)
        guard let registered = registration(containing: directory.path, defaults: defaults) else { return canonical }
        if let canonical,
           SessionWorkingDirectoryPath.canonicalURL(canonical.canonicalPath).path.count
           > SessionWorkingDirectoryPath.canonicalURL(registered.path).path.count {
            return canonical
        }
        // A removed explicit owner cannot silently become an ancestor's session.
        return projects.first { $0.id == registered.projectID }
    }

    private static func registration(containing path: String, defaults: UserDefaults)
        -> (path: String, projectID: ProjectID)? {
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        let stored = CockpitWorktreeResolution.registrations(in: defaults) {
            defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        }
        guard let match = stored.filter({ target == $0.key || target.hasPrefix($0.key + "/") }).max(by: {
            $0.key.count == $1.key.count ? $0.key < $1.key : $0.key.count < $1.key.count
        }), let id = UUID(uuidString: match.value) else { return nil }
        return (match.key, ProjectID(rawValue: id))
    }
}

/// The worktree choice in the new-session sheet.
struct WorktreeChoice: View {
    static let suggestion = String(
        localized: """
        Empfohlen: In diesem Projekt läuft schon eine Session. Ein eigener Worktree verhindert, dass \
        sich beide in die Quere kommen.
        """,
        bundle: .main,
    )
    static let explanation = String(
        localized: "Legt neben dem Projekt einen eigenen Checkout auf einem neuen Branch an.",
        bundle: .main,
    )

    @Binding var isOn: Bool
    @Binding var name: String
    let suggested: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(String(localized: "In eigenem Git-Worktree starten", bundle: .main), isOn: $isOn)
            if isOn {
                TextField(String(localized: "Name des Worktrees", bundle: .main), text: $name)
                    .textFieldStyle(.roundedBorder)
            }
            Text(suggested ? Self.suggestion : Self.explanation)
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension ModelSelectionSheet {
    /// The start directory: a new worktree when chosen, otherwise the selected folder.
    func resolvedWorkingDirectory() async -> String? {
        guard usesWorktree, !request.isExistingSession else { return workingDirectoryPath }
        do {
            let worktree = try await GitWorktrees.create(
                in: URL(fileURLWithPath: projectRootPath), name: worktreeName, executor: CockpitGitWorkspace.executor,
            )
            CockpitWorktrees.remember(worktree.path, projectID: request.session.projectID)
            CockpitOrchestrationLog.logger.notice("worktree created: \(worktree.lastPathComponent, privacy: .public)")
            return worktree.path
        } catch {
            workingDirectoryMessage = error.localizedDescription
            return nil
        }
    }
}
