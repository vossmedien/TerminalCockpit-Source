import CockpitInboxFeature
import Foundation

extension SessionTilePresentationStatus.Action {
    var title: String {
        switch self {
        case .authenticate: String(localized: "Anmelden", bundle: .main)
        case .repairRestore: String(localized: "Beheben", bundle: .main)
        case .reviewTrust: String(localized: "Im Terminal prüfen", bundle: .main)
        case .resumeGoal: String(localized: "Goal fortsetzen", bundle: .main)
        case .trustClaudeFolder: String(localized: "Ordner vertrauen", bundle: .main)
        case .retryLocalProcess: String(localized: "Erneut starten", bundle: .main)
        case .reconnect: String(localized: "Erneut verbinden", bundle: .main)
        case .closeTile: String(localized: "Kachel schließen", bundle: .main)
        }
    }

    var systemImage: String {
        switch self {
        case .authenticate: "person.badge.key"
        case .repairRestore: "wrench.and.screwdriver"
        case .reviewTrust: "checkmark.shield"
        case .resumeGoal: "play.circle"
        case .trustClaudeFolder: "checkmark.shield"
        case .retryLocalProcess: "arrow.clockwise"
        case .reconnect: "network"
        case .closeTile: "xmark.rectangle"
        }
    }

    var accessibilityHint: String {
        switch self {
        case .authenticate:
            String(localized: "Öffnet die Accountauswahl, um die Anmeldung zu erneuern", bundle: .main)
        case .repairRestore:
            String(localized: "Öffnet die Reparatur des Startverzeichnisses", bundle: .main)
        case .reviewTrust:
            String(
                localized: "Öffnet das Terminal, damit die Vertrauensabfrage bewusst beantwortet werden kann",
                bundle: .main,
            )
        case .resumeGoal:
            String(localized: "Bestätigt im Terminal die Fortsetzung des pausierten Goals", bundle: .main)
        case .trustClaudeFolder:
            String(localized: "Wählt in Claude Code „Yes, I trust this folder“", bundle: .main)
        case .retryLocalProcess:
            String(localized: "Öffnet die lokale Session; prüft bei Bedarf zuerst die Berechtigungen", bundle: .main)
        case .reconnect:
            String(localized: "Lädt Account- und Sessionkatalogstatus erneut", bundle: .main)
        case .closeTile:
            String(localized: "Schließt die Kachel; Verlauf und Goal bleiben erhalten", bundle: .main)
        }
    }
}

extension SessionTilePresentationStatus {
    static func restorationAction(
        for recovery: WorkspaceRestorationFailure.Recovery,
    ) -> Action? {
        switch recovery {
        case .authenticate: .authenticate
        case .repairWorkingDirectory: .repairRestore
        case .none: nil
        }
    }
}
