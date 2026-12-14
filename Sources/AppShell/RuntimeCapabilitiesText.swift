import CodexAPI
import Foundation

enum RuntimeCapabilitiesText {
    static func operation(_ operation: SessionRuntimeOperation) -> String {
        switch operation {
        case .resume: String(localized: "Verlauf fortsetzen", bundle: .main)
        case .fork: String(localized: "Verlauf abzweigen", bundle: .main)
        case .steer: String(localized: "Laufenden Turn steuern", bundle: .main)
        case .questions: String(localized: "Native Rückfragen", bundle: .main)
        case .persistence: String(localized: "Session über App-Neustart erhalten", bundle: .main)
        case .modelChange: String(localized: "Modellwechsel im Protokoll", bundle: .main)
        }
    }

    static func availability(_ availability: SessionRuntimeCapabilityAvailability) -> String {
        switch availability {
        case .supported: String(localized: "Im Protokoll unterstützt", bundle: .main)
        case .experimental: String(localized: "Experimentell", bundle: .main)
        case .unsupported: String(localized: "Im Protokoll nicht unterstützt", bundle: .main)
        case .unknown: String(localized: "Nicht belegt", bundle: .main)
        }
    }

    static func reason(_ reason: SessionRuntimeCapabilityReason) -> String {
        switch reason {
        case .nativeMethodMissing:
            String(localized: "Die benötigte Methode fehlt im gelesenen CLI-Protokoll.", bundle: .main)
        case .nativeSchemaUnavailable:
            String(localized: "Das CLI-Protokoll konnte nicht gelesen werden.", bundle: .main)
        case .nativeQuestionsUnverified:
            String(localized: "Rückfragen und Freigaben benötigen einen eigenen nativen Beleg.", bundle: .main)
        case .persistenceNeedsSessionEvidence:
            String(localized: "Die Erhaltung muss an der ausgewählten Session belegt werden.", bundle: .main)
        case .adapterRouteUnavailable:
            String(localized: "Für diesen Ausführungsweg liegt kein Fähigkeitsbeleg vor.", bundle: .main)
        }
    }
}
