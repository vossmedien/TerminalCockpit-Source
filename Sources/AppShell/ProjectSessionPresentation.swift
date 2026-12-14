import Foundation
import SessionFeature

extension ProjectSessionUnarchiveState {
    var isRunning: Bool {
        self == .running
    }

    var restoreActionTitle: String {
        switch self {
        case .idle:
            String(localized: "Wiederherstellen", bundle: .main)
        case .running:
            String(localized: "Wird wiederhergestellt …", bundle: .main)
        case .awaitingCatalogConfirmation:
            String(localized: "Katalog erneut laden", bundle: .main)
        }
    }

    var restoreAndOpenActionTitle: String {
        switch self {
        case .idle:
            String(localized: "Wiederherstellen und öffnen", bundle: .main)
        case .running:
            String(localized: "Wird wiederhergestellt und geöffnet …", bundle: .main)
        case .awaitingCatalogConfirmation:
            String(localized: "Katalog laden und öffnen", bundle: .main)
        }
    }
}

extension ProjectSessionReference {
    var stateTitle: String {
        archived ? String(localized: "Archiviert", bundle: .main) : status.localizedTitle
    }

    var metadata: String {
        let model = model ?? String(localized: "Modell nicht verfügbar", bundle: .main)
        let branch = branch ?? String(localized: "kein Branch", bundle: .main)
        let time = updatedAt.formatted(
            .dateTime.day().month(.abbreviated).hour().minute().locale(.autoupdatingCurrent),
        )
        return "\(account.name) · \(model) · \(branch) · \(time)"
    }

    var symbol: String {
        if reachability != .available {
            return "exclamationmark.triangle"
        }
        if archived {
            return "archivebox"
        }
        return switch status {
        case .active: "play.circle.fill"
        case .waitingOnApproval, .waitingOnUserInput: "hourglass.circle.fill"
        case .idle: "checkmark.circle"
        case .notLoaded: "pause.circle"
        case .systemError: "exclamationmark.octagon"
        case .unknown: "questionmark.circle"
        }
    }
}
