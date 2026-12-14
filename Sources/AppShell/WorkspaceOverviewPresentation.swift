import CoreDomain
import Foundation

struct WorkspaceOverviewPresentation: Equatable {
    enum Layout: Equatable {
        case grid
        case recentList
    }

    let eyebrow: String
    let title: String
    let message: String
    let symbol: String
    let layout: Layout

    static func resolve(
        destination: SidebarDestination,
        projectName: String?,
    ) -> Self {
        switch destination {
        case .allProjects, .agents, .history:
            Self(
                eyebrow: String(localized: "ARBEITSBEREICH", bundle: .main),
                title: String(localized: "Session-Raster", bundle: .main),
                message: String(
                    localized: "Ordne deine offenen Terminal-Sessions per Drag-and-drop so an, wie du arbeitest.",
                    bundle: .main,
                ),
                symbol: "square.grid.2x2",
                layout: .grid,
            )
        case .recent:
            Self(
                eyebrow: String(localized: "VERLAUF", bundle: .main),
                title: String(localized: "Zuletzt verwendet", bundle: .main),
                message: String(
                    localized: "Deine zuletzt aktiven Sessions in zeitlicher Reihenfolge.",
                    bundle: .main,
                ),
                symbol: "clock.arrow.trianglehead.counterclockwise.rotate.90",
                layout: .recentList,
            )
        case .project:
            Self(
                eyebrow: String(localized: "PROJEKT", bundle: .main),
                title: projectName ?? String(localized: "Projekt", bundle: .main),
                message: String(
                    localized: "Alle geöffneten Sessions dieses Projekts. Die Reihenfolge lässt sich frei anpassen.",
                    bundle: .main,
                ),
                symbol: "folder",
                layout: .grid,
            )
        case .favorites:
            favorites
        }
    }

    private static var favorites: Self {
        Self(
            eyebrow: String(localized: "SAMMLUNG", bundle: .main),
            title: String(localized: "Favoriten", bundle: .main),
            message: String(localized: "Schneller Zugriff auf markierte Sessions.", bundle: .main),
            symbol: "star",
            layout: .grid,
        )
    }
}
