import Foundation

public enum SessionCommandError: LocalizedError, Sendable {
    case accountUnavailable
    case emptyName
    case missingThreadID
    case sessionNotArchived
    case workReserveReached

    public var errorDescription: String? {
        switch self {
        case .accountUnavailable: String(localized: "Das zugehörige Accountprofil ist nicht verfügbar.", bundle: .main)
        case .emptyName: String(localized: "Der Sessionname darf nicht leer sein.", bundle: .main)
        case .missingThreadID: String(localized: "Die gespeicherte Thread-ID fehlt.", bundle: .main)
        case .sessionNotArchived: String(localized: "Diese Session ist nicht archiviert.", bundle: .main)
        case .workReserveReached: String(
                localized: "Accountreserve: Projektarbeit pausiert. Accountwechsel und Steuerung bleiben verfügbar.",
                bundle: .main,
            )
        }
    }
}
