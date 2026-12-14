import CodexAPI
import Foundation
import ReleaseChannelFeature

public extension CodexSessionStatus {
    var isActivelyRunning: Bool {
        switch self {
        case .active, .waitingOnApproval, .waitingOnUserInput: true
        case .idle, .notLoaded, .systemError, .unknown: false
        }
    }

    var localizedTitle: String {
        switch self {
        case .active: String(localized: "Läuft", bundle: .main)
        case .waitingOnApproval: String(localized: "Wartet auf Freigabe", bundle: .main)
        case .waitingOnUserInput: String(localized: "Wartet auf Eingabe", bundle: .main)
        case .idle: String(localized: "Bereit", bundle: .main)
        case .notLoaded: String(localized: "Nicht geladen", bundle: .main)
        case .systemError: String(localized: "Fehler", bundle: .main)
        case .unknown: String(localized: "Status unbekannt", bundle: .main)
        }
    }
}
