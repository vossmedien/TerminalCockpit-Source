import CompanionAPI
import Foundation

extension CockpitRootView {
    /// Global stop is independent of the phone's normal steering permission.
    func permitsCompanionCommandDuringGlobalStop(_ command: CompanionCommand) -> Bool {
        guard CockpitGlobalStopPolicy.shared.isStopped else { return true }
        switch command.action.sessionAction {
        // Capturing a task writes one board issue and starts no work, so the stop does not hold it back.
        case .pauseSession, .pauseOrchestration, .cancelSessionSummary, .updateInboxDisposition, .captureTask:
            return true
        default:
            explain(command.commandID, String(
                localized: "Alle Aktionen sind gestoppt. Gib Starts zuerst ausdrücklich am Mac frei.", bundle: .main,
            ))
            return false
        }
    }

    /// Under the launch hold the phone may read, pause and type into a running tile, but it starts or
    /// resumes nothing: a command queued before the launch would otherwise run unseen (AC-S5).
    /// Neither a global stop nor the launch hold lets this command through.
    func permitsCompanionCommandNow(_ command: CompanionCommand) -> Bool {
        permitsCompanionCommandDuringGlobalStop(command) && permitsCompanionCommandDuringLaunchHold(command)
    }

    func permitsCompanionCommandDuringLaunchHold(_ command: CompanionCommand) -> Bool {
        guard recoveryDecisionGate.holdsAutomaticWork else { return true }
        switch command.action.sessionAction {
        case .resumeSession, .startSession, .resumeOrchestration:
            explain(command.commandID, String(
                localized: "Der Start ist angehalten. Gib wartende Arbeit zuerst am Mac frei.", bundle: .main,
            ))
            return false
        default:
            return true
        }
    }
}
