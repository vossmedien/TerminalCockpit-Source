import CoreDomain
import DesignSystem
import Foundation
import PersistenceAPI
import SwiftUI

extension CockpitSidebar {
    func projectGroup(_ group: ProjectGroup, projection: CockpitSidebarProjection) -> some View {
        ForEach(group.sections, id: \.title) { section in
            if group.sections.count > 1, let title = section.title {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(CockpitSignal.secondary)
                    .padding(.leading, CockpitSpacing.small + 18)
                    .padding(.top, 4)
            }
            ForEach(section.projects, id: \.id) { project in
                projectRow(project, projection: projection).padding(.leading, 10)
            }
        }
    }

    @ViewBuilder
    func filterResults(_ matches: [PersistedProject], projection: CockpitSidebarProjection) -> some View {
        let title = String(localized: "Treffer: \(matches.count)", bundle: .main)
        if mode == .compact {
            // The narrow sidebar has no room for the word; it broke into syllables above the icons.
            SidebarMatchCount(count: matches.count, label: title)
        } else {
            SidebarSectionTitle(title: title)
        }
        if matches.isEmpty {
            Text(String(localized: "Kein Projekt passt", bundle: .main))
                .font(.callout).foregroundStyle(CockpitSignal.secondary)
                .padding(.horizontal, CockpitSpacing.small)
        }
        ForEach(matches, id: \.id) { project in
            projectRow(project, projection: projection)
        }
    }

    /// A status section opens and closes on a click anywhere in its header row; the narrow
    /// sidebar has no headers and always lists the projects.
    @ViewBuilder
    func pinnedSection(
        _ title: String,
        id: String,
        projects: [PersistedProject],
        projection: CockpitSidebarProjection,
        showsWhenEmpty: Bool = false,
    ) -> some View {
        if !projects.isEmpty || showsWhenEmpty {
            let open = mode == .compact || organizer.isSectionExpanded(id)
            if mode == .expanded {
                SidebarGroupHeader(
                    title: title, count: projects.count, isExpanded: open, isYourTurn: id == "waiting",
                ) {
                    withAnimation(CockpitMotion.standard(reduceMotion: reduceMotion)) { organizer.toggleSection(id) }
                }
            }
            if open {
                ForEach(projects, id: \.id) { project in
                    projectRow(project, projection: projection)
                }
            }
        }
    }

    @ViewBuilder
    func folderGroups(_ groups: [ProjectGroup], projection: CockpitSidebarProjection) -> some View {
        SidebarSectionTitle(title: String(localized: "Alle Projekte", bundle: .main))
        ForEach(groups) { group in
            let open = organizer.isExpanded(group.name)
            SidebarGroupHeader(
                title: group.name, count: group.sections.reduce(0) { $0 + $1.projects.count },
                isExpanded: open,
            ) {
                withAnimation(CockpitMotion.standard(reduceMotion: reduceMotion)) {
                    organizer.toggleGroup(group.name)
                }
            }
            if open {
                projectGroup(group, projection: projection)
            }
        }
    }
}
