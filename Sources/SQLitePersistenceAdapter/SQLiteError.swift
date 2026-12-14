import Foundation

public enum SQLitePersistenceError: Error, LocalizedError, Equatable {
    case openFailed(String)
    case operationFailed(String)
    case corruptData(String)
    case backupAlreadyExists
    case backupMissing
    case backupNewerThanApp(Int)

    public var errorDescription: String? {
        switch self {
        case let .openFailed(message): String(
                localized: "SQLite konnte nicht geöffnet werden: \(message)",
                bundle: .main,
            )
        case let .operationFailed(message): String(
                localized: "SQLite-Operation fehlgeschlagen: \(message)",
                bundle: .main,
            )
        case let .corruptData(message): String(
                localized: "Persistierte Daten sind beschädigt: \(message)",
                bundle: .main,
            )
        case .backupAlreadyExists: String(localized: "Das Backupziel existiert bereits.", bundle: .main)
        case .backupMissing: String(localized: "Die Backupdatei existiert nicht.", bundle: .main)
        case let .backupNewerThanApp(version): String(
                localized: "Das Backup benötigt die neuere Schemaversion \(version).",
                bundle: .main,
            )
        }
    }
}
