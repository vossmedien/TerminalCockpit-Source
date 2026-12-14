import CompanionAPI
import Foundation
import OrchestrationFeature

extension CockpitQuestion {
    /// The coordinator's suggestions where its round read this question; a goal wait began when its
    /// goal paused. Without such a round the question keeps no suggestions.
    func suggesting(_ answers: OrchestrationSuggestedAnswers?, waitingSince: Date? = nil) -> CockpitQuestion {
        var question = self
        question.suggestedOptions = answers?.options(for: self.question, askedAt: askedAt ?? waitingSince) ?? []
        return question
    }
}

extension CockpitRootView {
    /// Offers the coordinator's suggested answers on a question that lists no options of its own.
    func withSuggestedAnswers(_ question: CockpitQuestion) -> CockpitQuestion {
        guard let answers = orchestration?.suggestedAnswers[question.sessionID] else { return question }
        let waitingSince = question.route == .goalWait
            ? CockpitClaudeGoalWaits.wait(for: question.sessionID)?.since : nil
        return question.suggesting(answers, waitingSince: waitingSince)
    }
}

extension CompanionQuestion {
    /// The options the question lists, or the coordinator's suggestions marked as such for the iPhone.
    mutating func offerTextChoices(of question: CockpitQuestion) {
        let options = question.textChoices
        textOptions = options.isEmpty ? nil : options.map {
            .init(key: $0.key, label: $0.label, answer: $0.answer, detail: $0.detail)
        }
        textOptionsAreSuggestions = question.showsSuggestedChoices ? true : nil
    }
}
