import CoreDomain
import Foundation

/// What YOLO does with one question.
enum YoloStep: Equatable {
    /// Confirm; for an approval with the option to press. The note goes into the timeline line.
    case confirm(TerminalChoice?, note: String)
    /// Wait for Jev's pending verdict before anyone acts.
    case hold
    /// Leave it to the user.
    case none
}

/// Jev's part in one YOLO decision: whether the site is live, its verdict if any, whether it is pending.
struct JevVerdictInput {
    var mode: DecisionMode = .off
    var record: DecisionRecord?
    var isAwaiting = false
    var threshold = 0.9
}

/// YOLO with Jev in front of the word lists. Pure, so every path is testable with a fake verdict.
enum JevYoloDecider {
    /// A terminal approval: the fixed block list first, then, with Jev live, "reversible" and "serves the
    /// goal" both above the threshold. Without a verdict today's agreement rule applies. A finished
    /// plan is approved only when its session started with a routine plan; any other goes to the user.
    static func approval(
        _ question: CockpitQuestion, settings: OrchestrationSettings, projectPath: String, jev: JevVerdictInput,
        planApproval: SessionPlanApproval? = nil,
    ) -> YoloStep {
        let dialogText = question.choiceContext + "\n" + question.question
        let isShortPlan = PermissionDialog.isPlanApproval(
            prompt: question.choicePrompt ?? question.question, choices: question.choices,
        )
        guard let choice = OrchestrationYoloPolicy.approval(question, in: settings),
              CockpitPlanStart.yoloMayApprove(dialogText, approval: planApproval),
              !isShortPlan || planApproval == .routine,
              !PermissionDialog.switchesToBypassPermissions(choice.label) else { return .none }
        let context = question.choiceContext.split(separator: "\n").suffix(12).joined(separator: "\n")
        if TerminalApprovalBlocklist.reason(context, projectPath: projectPath) != nil {
            return .none
        }
        guard jev.mode == .live else { return .confirm(choice, note: "") }
        guard let record = jev.record, record.mode == .live else {
            return jev.isAwaiting ? .hold : .confirm(choice, note: "")
        }
        return record.verdict == ApprovalVerdict.approve ? .confirm(choice, note: note(record)) : .none
    }

    /// A typed yes/no: with Jev live only the category "yes/no" above the threshold confirms; the
    /// deterministic guard for money, credentials and pushes stays in front. Without a verdict the word
    /// list decides as before.
    static func yesNo(_ question: CockpitQuestion, settings: OrchestrationSettings, jev: JevVerdictInput) -> YoloStep {
        let wordList = OrchestrationYoloPolicy.confirms(question, in: settings)
        let isTyped = switch question.route {
        case .terminal, .orchestration: true
        case .openOnly, .delegation, .goalWait, .codexAsync: false
        }
        guard isTyped, jev.mode == .live, settings.confirmsYesNoAutomatically else {
            return wordList ? .confirm(nil, note: "") : .none
        }
        if settings.yoloKeepsSensitiveQuestions, OrchestrationYoloPolicy.isSensitive(question.question) {
            return .none
        }
        guard let record = jev.record, record.mode == .live else {
            if jev.isAwaiting {
                return .hold
            }
            return wordList ? .confirm(nil, note: "") : .none
        }
        guard record.verdict == DecisionCatalog.QuestionKind.yesNo.rawValue, record.confidence >= jev.threshold
        else { return .none }
        return .confirm(nil, note: note(record))
    }

    static func note(_ record: DecisionRecord) -> String {
        let confidence = record.confidence.formatted(.number.precision(.fractionLength(2)))
        return String(localized: " · Jev \(confidence)", bundle: .main)
    }
}

extension CockpitRootView {
    func yoloApproval(_ question: CockpitQuestion, settings: OrchestrationSettings) -> YoloStep {
        let path = workspaceSessions.first { $0.id == question.sessionID }?.path ?? ""
        return JevYoloDecider.approval(
            question, settings: settings, projectPath: path, jev: jevInput(question, site: .approval),
            planApproval: planApproval(for: question.sessionID),
        )
    }

    func yoloConfirms(_ question: CockpitQuestion, settings: OrchestrationSettings) -> YoloStep {
        JevYoloDecider.yesNo(question, settings: settings, jev: jevInput(question, site: .questionKind))
    }

    private func jevInput(_ question: CockpitQuestion, site: DecisionSite) -> JevVerdictInput {
        let jev = CockpitJev.shared
        let key = jevKey(for: question)
        return JevVerdictInput(
            mode: jev.mode(site, project: question.project), record: jev.cache[key]?[site],
            isAwaiting: jev.isAwaiting(key: key), threshold: jev.settings.threshold(for: site),
        )
    }
}
