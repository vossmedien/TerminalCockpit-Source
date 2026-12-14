import CompanionAPI
import CoreDomain
import Foundation

extension CockpitRootView {
    /// A fast acceptance; the model task runs outside the Companion tick, so cancel/answers remain reachable.
    func executeCompanionSummary(
        _ command: CompanionCommand,
        execution: CockpitCompanionExecution,
    ) -> CompanionCommandResult.Reason? {
        guard execution.isCurrent, let source = workspaceSessions.first(where: { $0.id.rawValue == command.sessionID }),
              source.accountID.rawValue == command.sourceAccountID,
              source.threadID == command.sourceThreadID else {
            explain(command.commandID, "Die Session hat inzwischen einen anderen Verlauf. Bitte Ansicht aktualisieren.")
            return .targetGone
        }
        if command.action == .cancelSessionSummary {
            guard let id = command.summaryRequestID, summaries.result(for: source)?.requestID == id else {
                return .targetGone
            }
            cancelSummary(source, requestID: id, stillWanted: { execution.isCurrent })
            return nil
        }
        guard let target = command.summaryTarget else { return .malformed }
        do {
            try startSummary(source, target: target, requestID: command.commandID, authorize: execution.authorize)
            return nil
        } catch {
            explain(command.commandID, error.localizedDescription)
            return .failed
        }
    }
}
