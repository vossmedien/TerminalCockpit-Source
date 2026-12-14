import Foundation
import Observation

/// What the user typed or picked on a question card, kept by question rather than by the card: only
/// one card is open at a time, and a card leaves while its dialog is being sent. Switching cards or a
/// failed send kept nothing before (review of a694aebb).
@MainActor
@Observable
final class CockpitQuestionDrafts {
    static let shared = CockpitQuestionDrafts()

    private(set) var replies: [String: String] = [:]
    private(set) var dialogs: [String: QuestionDialogAnswers] = [:]
    /// Dialogs whose last send stopped before the terminal took it.
    private(set) var failedDialogs: Set<String> = []

    func reply(for id: String) -> String {
        replies[id] ?? ""
    }

    func setReply(_ text: String, for id: String) {
        replies[id] = text.isEmpty ? nil : text
    }

    /// The collected answers from `start` on; answers from another start belong to another page.
    func answers(for id: String, start: Int) -> QuestionDialogAnswers {
        dialogs[id].flatMap { $0.start == start ? $0 : nil } ?? QuestionDialogAnswers(start: start)
    }

    func setAnswers(_ answers: QuestionDialogAnswers, for id: String) {
        dialogs[id] = answers
    }

    func noteDialogSend(_ id: String, sent: Bool) {
        if sent {
            dialogs[id] = nil
            failedDialogs.remove(id)
        } else {
            failedDialogs.insert(id)
        }
    }

    func clearFailure(_ id: String) {
        failedDialogs.remove(id)
    }

    /// Drafts go with their question once it closed.
    func retain(_ open: Set<String>) {
        if !replies.keys.allSatisfy(open.contains) {
            replies = replies.filter { open.contains($0.key) }
        }
        if !dialogs.keys.allSatisfy(open.contains) {
            dialogs = dialogs.filter { open.contains($0.key) }
        }
        if !failedDialogs.isSubset(of: open) {
            failedDialogs = failedDialogs.intersection(open)
        }
    }
}
