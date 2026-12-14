import CockpitInboxFeature
import Foundation
import PersistenceAPI

/// The sidebar's folder groups and projects root, computed once per change of the projects they
/// group instead of in every sidebar body: the localized sorts and path splits ran on each status
/// change of any tile (sample of build 1615: sidebar grouping ~4 % of the main thread at rest).
/// ADR 0043, P2.
@MainActor
enum SidebarGroupingMemo {
    private struct Key: Equatable {
        let projects: [PersistedProject]
        let root: String?
        let fallback: String
    }

    private static var groups: (key: Key, value: [ProjectGroup])?
    private static var root: (paths: [String], value: String?)?
    private(set) static var computations = 0

    static func grouping(_ projects: [PersistedProject], root: String?, fallback: String) -> [ProjectGroup] {
        let key = Key(projects: projects, root: root, fallback: fallback)
        if let groups, groups.key == key {
            return groups.value
        }
        let value = ProjectGroup.grouping(projects, root: root, fallback: fallback)
        computations += 1
        groups = (key, value)
        return value
    }

    static func commonRoot(of paths: [String]) -> String? {
        if let root, root.paths == paths {
            return root.value
        }
        let value = ProjectFolderCategory.commonRoot(of: paths)
        root = (paths, value)
        return value
    }
}
