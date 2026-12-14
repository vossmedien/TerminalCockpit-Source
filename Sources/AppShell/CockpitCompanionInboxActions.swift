import AutomationDomain
import CompanionAPI
import Foundation

extension CockpitRootView {
    func updateInboxFromCompanion(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard execution.isCurrent, isPrimaryWindow, let automation, let mutation = command.inboxMutation,
              mutation.isValid(now: Date()) else { return .malformed }
        do {
            guard let item = try await automation.inbox.item(id: mutation.eventID) else { return .targetGone }
            try execution.require()
            guard item.event.revision == mutation.eventRevision,
                  item.disposition.revision == mutation.dispositionRevision else {
                explain(command.commandID, "Die Mitteilung wurde inzwischen geändert. Bitte aktualisieren.")
                return .failed
            }
            var next = item.disposition
            switch mutation.operation {
            case .ignore: next.visibility = .ignored; next.snoozedUntil = nil
            case .restore: next.visibility = .normal; next.snoozedUntil = nil; next.restoredAt = Date()
            case .archive: next.visibility = .archived; next.snoozedUntil = nil
            case .markRead: next.readAt = Date()
            case .markUnread: next.readAt = nil
            case .snooze: next.visibility = .normal; next.snoozedUntil = mutation.snoozedUntil
            }
            next.updatedAt = Date()
            next.revision += 1
            try execution.require()
            let permit = execution.permit
            let validateAccess = execution.validateAccess
            try await automation.inbox.applyDisposition(
                next, expectedRevision: mutation.dispositionRevision, expectedEventRevision: mutation.eventRevision,
                authorize: { try permit.validate(); try validateAccess() },
            )
            refreshQuestionCenter()
            return nil
        } catch {
            explain(command.commandID, "Die Mitteilung konnte nicht geändert werden. Bitte aktualisieren.")
            return .failed
        }
    }
}
