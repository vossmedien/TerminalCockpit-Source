import Foundation
import PersistenceAPI

enum WorkspaceTileSanitationPlan: Equatable {
    case unchanged
    case persistFromPrimary
    case skipSecondary

    init(
        sanitizedTiles: [PersistedWorkspaceTile],
        restoredTiles: [PersistedWorkspaceTile],
        isPrimaryWindow: Bool,
    ) {
        guard sanitizedTiles != restoredTiles else {
            self = .unchanged
            return
        }
        self = isPrimaryWindow ? .persistFromPrimary : .skipSecondary
    }
}

enum WorkspaceTileMigrationNoticePolicy {
    static func notice(
        tileMigrationFailed: Bool,
        existingNotice: ProjectNotice?,
    ) -> ProjectNotice? {
        guard tileMigrationFailed, existingNotice == nil else { return nil }
        return ProjectNotice(
            title: String(localized: "Alte Kacheldaten konnten nicht bereinigt werden", bundle: .main),
            message: String(
                localized: """
                Terminal Cockpit ignoriert die ungültigen Kacheln für diesen Start. \
                Versuche es nach dem nächsten App-Start erneut.
                """,
                bundle: .main,
            ),
        )
    }
}
