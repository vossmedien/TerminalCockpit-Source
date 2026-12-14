import CoreDomain
import Foundation

/// The orchestrator's view of a project in the shared status language: the session's live state
/// wins, the orchestrator adds what only it knows (a decision is needed, the goal is met). A
/// decision it judged before the main agent went back to work is stale, and so is one the user
/// answered in the session since: `judged` is the status as far as it still holds
/// (`OrchestrationController.currentStatus(of:userTurnAt:)`), the recorded one without it.
enum OrchestrationProjectStatus {
    static func status(
        task: OrchestrationTask, live: SessionStatus?, judged: OrchestrationTaskStatus? = nil,
    ) -> SessionStatus {
        let judged = judged ?? task.snapshot.status
        if judged == .decisionRequired, live != .working {
            return .waiting
        }
        if let live {
            return live == .ready && judged == .completed ? .done : live
        }
        switch judged {
        case .working: return .working
        case .completed: return .done
        case .decisionRequired: return .waiting
        case .waiting, .unknown: return .ready
        }
    }

    /// A hint where the orchestrator's view and the session differ, or the quota moves it.
    static func hint(task: OrchestrationTask, live: SessionStatus?, isQuotaPaused: Bool) -> String? {
        if isQuotaPaused {
            return String(localized: "Kontingent leer · wird umgezogen", bundle: .main)
        }
        if task.snapshot.status == .working, live == .ready || live == .stopped {
            return String(localized: "Der Orchestrator erwartet Arbeit, die Session steht aber still.", bundle: .main)
        }
        if task.snapshot.status == .completed {
            return String(localized: "Vom Orchestrator als erledigt eingeschätzt", bundle: .main)
        }
        return nil
    }
}
