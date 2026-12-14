import CockpitInboxFeature
import Foundation

/// Why the last answer to a question did not go in, in the user's words, for the iPhone: a
/// failure the phone only saw as "Auf dem Mac fehlgeschlagen" left the user guessing (30.09.2026).
/// Keyed by the delivery's action ID, so a note of one attempt never labels another.
@MainActor
enum CockpitQuestionDelivery {
    enum Kind {
        /// A real failure; sending again may work.
        case failed
        /// No error: an earlier answer is on its way, or the question was answered already.
        case handled
        /// The question or its route is gone; sending again cannot work.
        case gone
        /// The input line never became free: nothing was typed, sending again may work.
        case unsent
    }

    struct Failure {
        let text: String
        var kind = Kind.failed
    }

    /// The action ID of the delivery running for each question.
    static var actions: [String: UUID] = [:]
    /// Only the iPhone path reads these; the rest are dropped when too many pile up.
    private static var failures: [UUID: Failure] = [:]

    static func take(_ actionID: UUID) -> Failure? {
        failures.removeValue(forKey: actionID)
    }

    static func has(_ actionID: UUID) -> Bool {
        failures[actionID] != nil
    }

    /// The note without taking it; the iPhone path still reads it.
    static func peek(_ actionID: UUID) -> Failure? {
        failures[actionID]
    }

    static func note(_ actionID: UUID?, _ text: String, _ kind: Kind = .failed) {
        guard let actionID else { return }
        if failures.count > 40 {
            failures.removeAll()
        }
        failures[actionID] = .init(text: text, kind: kind)
    }

    static func note(question: String, _ text: String, _ kind: Kind = .failed) {
        note(actions[question], text, kind)
    }

    static let answeredAlreadyText = String(
        localized: "Diese Frage wurde am Mac schon beantwortet.", bundle: .main,
    )
    static let inFlightText = String(
        localized: "Nicht übernommen: Eine frühere Antwort auf diese Frage ist noch unterwegs.", bundle: .main,
    )
    static let answeredInTileText = String(
        localized: """
        In der Session wurde inzwischen selbst geantwortet; die Antwort wurde nicht zusätzlich getippt.
        """,
        bundle: .main,
    )
    static let questionChangedText = String(
        localized: "Die Frage hat sich inzwischen geändert oder wurde anders beantwortet.", bundle: .main,
    )

    /// Why a route took an answer without a more precise reason.
    static func fallback(route: String) -> Failure {
        switch route {
        case "delegation":
            .init(text: String(localized: "Die Delegation ist nicht mehr offen.", bundle: .main), kind: .gone)
        case "goal":
            .init(text: String(localized: "Das Ziel wartet nicht mehr.", bundle: .main), kind: .gone)
        case "orchestration":
            .init(text: String(localized: "Der Orchestrator hat die Antwort nicht angenommen.", bundle: .main))
        default:
            .init(text: String(
                localized: "Die Frage im Terminal hat sich inzwischen geändert; bitte die neue beantworten.",
                bundle: .main,
            ), kind: .gone)
        }
    }
}

/// Questions whose answer is being delivered right now.
@MainActor
enum CockpitQuestionInFlight {
    static var ids = Set<String>()
}

extension CockpitRootView {
    func noteQuestionDeliveryFallback(_ question: CockpitQuestion, actionID: UUID) {
        guard !CockpitQuestionDelivery.has(actionID) else { return }
        let fallback = CockpitQuestionDelivery.fallback(route: question.routeName)
        CockpitQuestionDelivery.note(actionID, fallback.text, fallback.kind)
    }

    /// An answer to this question is being delivered right now (the Mac's banner replies use it).
    func isAnswerInFlight(_ questionID: String) -> Bool {
        CockpitQuestionInFlight.ids.contains(questionID)
    }
}

/// Set by an answer's "still wanted" check when the user answered in the tile meanwhile.
@MainActor
final class CockpitAnsweredThere {
    var value = false
}
