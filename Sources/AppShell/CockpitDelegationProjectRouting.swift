import Foundation
import PersistenceAPI

extension CockpitRootView {
    /// A registered worktree belongs to its recorded project, even beside another project's root.
    /// Missing registrations never turn a foreign checkout into the lead's own project.
    static func resolveDelegationProject(
        _ target: String, in projects: [PersistedProject], defaults: UserDefaults = .cockpit,
    ) -> PersistedProject? {
        guard target.hasPrefix("/") else { return resolveProject(target, in: projects) }
        return CockpitWorktrees.project(
            containing: URL(fileURLWithPath: target), projects: projects, defaults: defaults,
        )
    }
}
