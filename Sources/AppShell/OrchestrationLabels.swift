import CoreDomain
import Foundation
import ReleaseChannelFeature

extension OrchestrationMode {
    var title: String {
        switch self {
        case .observe: String(localized: "Beobachten", bundle: .main)
        case .suggest: String(localized: "Vorschlagen", bundle: .main)
        case .steer: String(localized: "Steuern", bundle: .main)
        }
    }
}

extension OrchestrationTaskStatus {
    var title: String {
        switch self {
        case .working: String(localized: "In Arbeit", bundle: .main)
        case .waiting: String(localized: "Wartet", bundle: .main)
        case .decisionRequired: String(localized: "Entscheidung nötig", bundle: .main)
        case .completed: String(localized: "Als erledigt eingeschätzt", bundle: .main)
        case .unknown: String(localized: "Unzureichend belegt", bundle: .main)
        }
    }
}

extension OrchestrationSubagentSnapshot {
    var statusTitle: String {
        switch status {
        case "active": String(localized: "Arbeitet", bundle: .main)
        case "idle": String(localized: "Bereit", bundle: .main)
        case "notLoaded": String(localized: "Nicht geladen", bundle: .main)
        case "systemError": String(localized: "Laufzeitfehler", bundle: .main)
        default: String(localized: "Status unbekannt", bundle: .main)
        }
    }
}

extension OrchestrationWorkPackageStatus {
    var title: String {
        switch self {
        case .planned: String(localized: "Geplant", bundle: .main)
        case .working: String(localized: "In Arbeit", bundle: .main)
        case .waiting: String(localized: "Wartet", bundle: .main)
        case .blocked: String(localized: "Blockiert", bundle: .main)
        case .resultSubmitted: String(localized: "Ergebnis abgegeben", bundle: .main)
        case .integrated: String(localized: "Integriert", bundle: .main)
        case .verified: String(localized: "Geprüft abgeschlossen", bundle: .main)
        case .failed: String(localized: "Fehlgeschlagen", bundle: .main)
        case .cancelled: String(localized: "Abgebrochen", bundle: .main)
        case .unknown: String(localized: "Unbekannt", bundle: .main)
        }
    }
}

extension OrchestrationDeliveryState {
    var title: String {
        switch self {
        case .notRequested: String(localized: "Beobachtung", bundle: .main)
        case .proposed: String(localized: "Vorschlag", bundle: .main)
        case .preparingDelivery: String(localized: "Wird geprüft", bundle: .main)
        case .sending: String(localized: "Wird zugestellt", bundle: .main)
        case .unknown: String(localized: "Zustellung ungeklärt", bundle: .main)
        case .accepted: String(localized: "Von der Session angenommen · Wirkung offen", bundle: .main)
        case .superseded: String(localized: "Durch geänderten Auftrag abgelöst", bundle: .main)
        case .effective: String(localized: "Wirkung belegt", bundle: .main)
        case .failed: String(localized: "Fehlgeschlagen", bundle: .main)
        case .cancelled: String(localized: "Verworfen", bundle: .main)
        }
    }
}
