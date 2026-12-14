import BoardFeature
import CoreDomain
import Foundation

/// The overview's words for the board's pure types; the types themselves carry no user text.
enum CockpitSituationTexts {
    static func link(_ link: BoardEvidenceLink) -> String {
        switch link {
        case .userWording: String(localized: "Nutzerwortlaut", bundle: .main)
        case .briefing: String(localized: "Briefing", bundle: .main)
        case .subIssues: String(localized: "Sub-Issues", bundle: .main)
        case .commits: String(localized: "Commits", bundle: .main)
        case .candidate: String(localized: "Kandidat", bundle: .main)
        case .e2eRecording: String(localized: "E2E-Aufnahme", bundle: .main)
        case .reviewStages: String(localized: "Prüfung je Stufe", bundle: .main)
        case .merge: String(localized: "Merge", bundle: .main)
        case .delivered: String(localized: "Geliefert in", bundle: .main)
        case .userConfirmation: String(localized: "Nutzerbestätigung", bundle: .main)
        }
    }

    static func nextStep(_ link: BoardEvidenceLink) -> String {
        switch link {
        case .userWording: String(localized: "Nutzerwortlaut im Issue festhalten", bundle: .main)
        case .briefing: String(localized: "Lead schreibt das Briefing mit den Pflichtabschnitten", bundle: .main)
        case .subIssues: String(localized: "Lead teilt das Issue in Sub-Issues auf", bundle: .main)
        case .commits: String(localized: "Worker setzt um und committet auf seinem Branch", bundle: .main)
        case .candidate: String(localized: "Kandidat bauen und als Build oder Revision eintragen", bundle: .main)
        case .e2eRecording: String(localized: "E2E-Schritt auf dem aktuellen Kandidaten aufnehmen", bundle: .main)
        case .reviewStages: String(localized: "Pflichtstufen unabhängig prüfen lassen (ADR 0048)", bundle: .main)
        case .merge: String(localized: "Commit in den Default-Branch des Remotes integrieren", bundle: .main)
        case .delivered: String(localized: "Ausliefern und die gelieferte Revision nachweisen", bundle: .main)
        case .userConfirmation:
            String(localized: "In „Bitte prüfen“ mit Passt oder Noch kaputt antworten", bundle: .main)
        }
    }
}
