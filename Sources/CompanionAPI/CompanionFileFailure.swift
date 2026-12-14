import Foundation

public enum CompanionFileFailure: Error, LocalizedError, Equatable, Sendable {
    case unavailable, denied, oversized, unsupported, changed, offline

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Die verlinkte Datei ist nicht mehr verfügbar. Bitte den Verlauf aktualisieren."
        case .denied: "Diese Datei ist für die zugehörige Session nicht freigegeben."
        case .oversized: "Die Datei ist für die Vorschau zu groß (höchstens 600 KB)."
        case .unsupported: "Dieser Dateityp ist für die Übertragung nicht freigegeben."
        case .changed: "Die Datei oder ihre Session hat sich geändert. Bitte erneut öffnen."
        case .offline: "Die Datei konnte nicht vom Mac geladen werden. Bitte Verbindung prüfen."
        }
    }
}
