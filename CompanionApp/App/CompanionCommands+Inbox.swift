import CompanionAPI
import Foundation
import UIKit

extension CompanionCommands {
    func installInboxActions() {
        CompanionInboxActions.shared.install { [weak self] request in
            guard let self, await sync.refreshConnectionIfNeeded(),
                  (sync.heartbeat?.accessLevel ?? .off) >= .readOnly else {
                throw InboxDeliveryFailure.message("Der Mac ist nicht erreichbar oder erlaubt keine Mitteilungsaktion.")
            }
            let operation: CompanionInboxMutation.Operation = switch request.disposition {
            case .ignore: .ignore
            case .restore: .restore
            case .markRead: .markRead
            case .markUnread: .markUnread
            case .archive: .archive
            }
            let mutation = CompanionInboxMutation(
                eventID: request.eventID, eventRevision: request.eventRevision,
                dispositionRevision: request.dispositionRevision,
                operation: operation,
            )
            let command = existingInboxCommand(mutation) ?? makeInboxCommand(mutation)
            if let result = result(for: command.commandID) {
                return try checkInboxResult(result)
            }
            guard await send(command, label: "Mitteilung ändern") != nil else {
                throw InboxDeliveryFailure
                    .message("Nicht an iCloud übermittelt. Erneut senden verwendet dieselbe Aktion.")
            }
            let deadline = min(command.expiresAt, Date().addingTimeInterval(30))
            while Date() < deadline {
                try Task.checkCancellation()
                await sync.refresh()
                if let result = result(for: command.commandID) {
                    return try checkInboxResult(result)
                }
                try await Task.sleep(for: .seconds(2))
            }
            throw InboxDeliveryFailure
                .message("An den Mac übermittelt; Bestätigung noch offen. Der Versandstatus bleibt erhalten.")
        }
    }

    private func existingInboxCommand(_ mutation: CompanionInboxMutation) -> CompanionCommand? {
        deliveries.last {
            $0.command.action == .updateInboxDisposition && $0.command.inboxMutation == mutation
                && $0.command.expiresAt > Date()
        }?.command
    }

    private func makeInboxCommand(_ mutation: CompanionInboxMutation) -> CompanionCommand {
        var command = CompanionCommand(action: .updateInboxDisposition, deviceName: UIDevice.current.name)
        command.inboxMutation = mutation
        return command
    }

    private func checkInboxResult(_ result: CompanionCommandResult) throws {
        guard result.outcome == .executed else {
            throw InboxDeliveryFailure
                .message(result.detail ?? "Die Mitteilung wurde nicht geändert. Bitte aktualisieren.")
        }
    }
}

private enum InboxDeliveryFailure: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case let .message(text): text
        }
    }
}
