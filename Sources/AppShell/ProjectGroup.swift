import Foundation
import PersistenceAPI

/// A sidebar group of projects with its sections (see ``ProjectFolderCategory``).
struct ProjectGroup: Identifiable {
    struct Section {
        let title: String?
        let projects: [PersistedProject]
    }

    var id: String {
        name
    }

    let name: String
    let sections: [Section]

    /// `root` nil switches folder grouping off; a project's own group always wins.
    static func grouping(_ projects: [PersistedProject], root: String?, fallback: String) -> [ProjectGroup] {
        var byGroup: [String: [(project: PersistedProject, section: String?)]] = [:]
        for project in projects {
            let category = root.flatMap { ProjectFolderCategory.of(path: project.canonicalPath, root: $0) }
            let group = project.groupName ?? category?.group ?? fallback
            byGroup[group, default: []].append((project, project.groupName == nil ? category?.section : nil))
        }
        let groups: [ProjectGroup] = byGroup.map { name, members in
            ProjectGroup(name: name, sections: sections(of: members))
        }
        return groups.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func sections(of members: [(project: PersistedProject, section: String?)]) -> [Section] {
        var bySection: [String: [PersistedProject]] = [:]
        for member in members {
            bySection[member.section ?? "", default: []].append(member.project)
        }
        let sections: [Section] = bySection.map { title, projects in
            let sorted = projects.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return Section(title: title.isEmpty ? nil : title, projects: sorted)
        }
        return sections.sorted { ($0.title ?? "").localizedStandardCompare($1.title ?? "") == .orderedAscending }
    }
}
