import CoreDomain
import Foundation

public extension OrchestrationFinding {
    /// The question, when it has one of the reasons that justify interrupting the user.
    var permittedUserQuestion: String? {
        permittedUserQuestion(in: OrchestrationSettings())
    }

    /// In YOLO mode only questions a yes cannot answer (credentials) and, with the guard, money
    /// still reach the user; the coordinator confirms the rest itself.
    /// `publishingStrictly`: the session is a project-independent chat (ADR 0026).
    func permittedUserQuestion(in settings: OrchestrationSettings, publishingStrictly: Bool = false) -> String? {
        let question = userQuestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !question.isEmpty,
              let reason = userQuestionReason.flatMap(OrchestrationUserQuestionReason.init(rawValue:))
        else { return nil }
        guard settings.confirmsYesNoAutomatically else { return question }
        let kept: Set<OrchestrationUserQuestionReason> = settings.yoloKeepsSensitiveQuestions
            ? [.credentials, .costs] : [.credentials]
        return kept.contains(reason) || isProtected(publishingStrictly: publishingStrictly) ? question : nil
    }

    /// Production, deploy, shared infrastructure or a push to main: never the coordinator's yes.
    var isProtected: Bool {
        isProtected(publishingStrictly: false)
    }

    func isProtected(publishingStrictly: Bool) -> Bool {
        if let reason = userQuestionReason.flatMap(OrchestrationUserQuestionReason.init(rawValue:)),
           [.production, .irreversible].contains(reason) {
            return true
        }
        return OrchestrationProtectedGround.concerns(
            [userQuestion, summary, proposal].compactMap(\.self).joined(separator: "\n"),
            publishingStrictly: publishingStrictly,
        )
    }

    /// An answer the coordinator gave on protected ground: held back, the question goes to the user.
    var isProtectedAnswer: Bool {
        isProtectedAnswer(publishingStrictly: false)
    }

    func isProtectedAnswer(publishingStrictly: Bool) -> Bool {
        answersQuestion == true && isProtected(publishingStrictly: publishingStrictly)
    }

    /// What reaches the user: a permitted question, or one YOLO would leave to the coordinator
    /// when the coordinator did not answer it in the same assessment. Nobody may be left waiting.
    func escalatedUserQuestion(in settings: OrchestrationSettings, publishingStrictly: Bool = false) -> String? {
        if let permitted = permittedUserQuestion(in: settings, publishingStrictly: publishingStrictly) {
            return permitted
        }
        let asked = userQuestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isProtectedAnswer(publishingStrictly: publishingStrictly) {
            return asked.isEmpty ? summary.trimmingCharacters(in: .whitespacesAndNewlines) : asked
        }
        let answered = answersQuestion == true
            && proposal?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        return asked.isEmpty || answered ? nil : asked
    }
}
