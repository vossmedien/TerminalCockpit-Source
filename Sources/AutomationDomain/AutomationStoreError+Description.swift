import Foundation

extension AutomationStoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound: "Der Eintrag ist nicht mehr vorhanden."
        case let .revisionConflict(expected, actual):
            """
            Der Eintrag wurde inzwischen geändert (Revision \(actual), erwartet \(expected)). Bitte \
            aktualisieren.
            """
        case let .invalidInput(detail): detail
        case .identityConflict:
            """
            Dieselbe Auftrags-ID gehört zu einem anderen Inhalt. Es wurde nichts erneut \
            ausgeführt.
            """
        case .unavailable: "Die Speicherung ist derzeit nicht verfügbar."
        }
    }
}
