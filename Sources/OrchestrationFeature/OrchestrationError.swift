import Foundation

public enum OrchestrationError: Error, LocalizedError, Sendable {
    case quotaRestricted
    case providerRateLimited
    case unavailable
    case evaluationTimedOut
    case stale
    case permissionChanged
    case permissionUpdateUnsupported
    case modelUnavailable
    case notManaged
    case invalidAssessment
    case contextWindowExceeded
    /// The user answered the session's open question, or their answer is on its way.
    case answeredByUser
    /// YOLO confirmed the session's open question, or its confirmation is on its way.
    case answeredAutomatically
    /// The Claude coordinator has no explicitly chosen Claude account; it never falls back to `~/.claude`.
    case claudeAccountMissing
    /// The OpenCode coordinator has no signed-in OpenCode account; it never runs in an unlisted home.
    case openCodeAccountMissing

    var isAvailabilityFailure: Bool {
        self == .unavailable || self == .providerRateLimited || self == .evaluationTimedOut
    }

    public var errorDescription: String? {
        switch self {
        case .quotaRestricted: String(localized: "Kontingentreserve: Automatische Arbeit ist gesperrt.", bundle: .main)
        case .providerRateLimited: String(
                localized: """
                Der Anbieter meldet ein Anfragelimit oder aufgebrauchtes Kontingent (HTTP 429). \
                Bitte Account wechseln oder die Freigabe abwarten.
                """, bundle: .main,
            )
        case .unavailable: String(
                localized: "Der Orchestrator ist nicht erreichbar. Sende die Nachricht neu, sobald er verbunden ist.",
                bundle: .main,
            )
        case .evaluationTimedOut: String(
                localized: "Die Orchestrator-Planung hat ihr Zeitlimit erreicht und wurde unterbrochen.",
                bundle: .main,
            )
        case .contextWindowExceeded: String(
                localized: "Der bisherige Verlauf passt nicht in das gewählte Modell.",
                bundle: .main,
            )
        case .stale: String(localized: "Der Arbeitsstand hat sich geändert. Bitte erneut prüfen.", bundle: .main)
        case .permissionChanged: String(localized: "Die Freigabe für diesen Eingriff gilt nicht mehr.", bundle: .main)
        case .permissionUpdateUnsupported: String(
                localized: "Die laufende Sitzung unterstützt keine native Berechtigungsänderung.", bundle: .main,
            )
        case .modelUnavailable: String(
                localized: "Die vorgeschlagene Modellkonfiguration ist nicht verfügbar.", bundle: .main,
            )
        case .notManaged: String(
                localized: "Diese Sitzung ist noch nicht mit der gemeinsamen Laufzeit verbunden.",
                bundle: .main,
            )
        case .invalidAssessment: String(
                localized: "Die Bewertung enthält keine gültige Zuordnung oder Begründung.", bundle: .main,
            )
        case .answeredByUser: String(
                localized: "Der Nutzer beantwortet die Frage selbst; der Koordinator schickt nichts.",
                bundle: .main,
            )
        case .answeredAutomatically: String(
                localized: "YOLO hat die Frage bestätigt; der Koordinator schickt nichts.",
                bundle: .main,
            )
        case .claudeAccountMissing: String(
                localized: """
                Für den Claude-Koordinator ist kein Claude-Konto gewählt. Unter Accounts ein Claude-Konto \
                hinzufügen und es in den Orchestrierungseinstellungen auswählen.
                """, bundle: .main,
            )
        case .openCodeAccountMissing: String(
                localized: """
                Für den OpenCode-Koordinator ist kein angemeldetes OpenCode-Konto vorhanden. Unter Accounts \
                ein OpenCode-Konto anlegen und anmelden.
                """, bundle: .main,
            )
        }
    }
}
