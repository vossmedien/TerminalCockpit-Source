import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import ReleaseChannelFeature

/// Retains a failed answer for its original question and runtime, including across a missed read.
/// A newer instance with the same visible wording never borrows those words.
@MainActor
@Observable
final class CockpitQuestionHeldReplies {
    private struct Entry {
        let question: CockpitQuestion
        let source: CockpitQuestionNotificationBinding.Source?
        var text: String?
        var isDelivering: Bool
        var holdsCoordinator = true

        @MainActor func matches(_ other: CockpitQuestion) -> Bool {
            CockpitQuestionPresentationSnoozes.key(question) == CockpitQuestionPresentationSnoozes.key(other)
                && question.route == other.route && question.source == other.source
        }
    }

    private var entries: [Entry] = []

    func begin(_ question: CockpitQuestion, source: CockpitQuestionNotificationBinding.Source?) {
        if let index = entries.firstIndex(where: { $0.matches(question) && $0.source == source }) {
            entries[index].text = nil
            entries[index].isDelivering = true
            entries[index].holdsCoordinator = true
        } else {
            entries.append(.init(question: question, source: source, isDelivering: true))
        }
    }

    func finish(_ question: CockpitQuestion, text: String?) {
        guard let index = entries.firstIndex(where: { $0.isDelivering && $0.matches(question) }) else { return }
        entries[index].isDelivering = false
        entries[index].text = text
    }

    func offer(_ text: String, for question: CockpitQuestion, source: CockpitQuestionNotificationBinding.Source?) {
        if let index = entries.firstIndex(where: { $0.matches(question) && $0.source == source }) {
            entries[index].text = text
        } else {
            entries.append(.init(question: question, source: source, text: text, isDelivering: false))
        }
    }

    func offers(
        for questions: [CockpitQuestion],
        source: (CockpitQuestion) -> CockpitQuestionNotificationBinding.Source?,
    ) -> [String: String] {
        var offered: [String: String] = [:]
        for question in questions {
            if let entry = entries.first(where: { $0.matches(question) && $0.source == source(question) }),
               entry.holdsCoordinator, !entry.isDelivering, let text = entry.text {
                offered[question.id] = text
            }
        }
        return offered
    }

    func retainedText(for question: CockpitQuestion) -> String? {
        entries.first { $0.matches(question) && $0.text != nil }?.text
    }

    /// Keep the words for review after closure, but release their authority over later work.
    func settle(_ question: CockpitQuestion) {
        for index in entries.indices where entries[index].matches(question) {
            entries[index].holdsCoordinator = false
        }
    }

    func settleSuperseded(by current: [CockpitQuestion]) {
        for index in entries.indices where current.contains(where: {
            $0.id == entries[index].question.id && !entries[index].matches($0)
        }) {
            entries[index].holdsCoordinator = false
        }
    }

    /// A missed observation hides the card, not the user's pending answer to its original source.
    /// `released`: questions whose unsent words hold nothing back (an owed one, which nothing closes).
    func hasUnsentReply(
        for sessionID: SessionID, source: (CockpitQuestion) -> CockpitQuestionNotificationBinding.Source?,
        unless released: (CockpitQuestion) -> Bool = { _ in false },
    ) -> Bool {
        entries.contains {
            $0.question.sessionID == sessionID && $0.holdsCoordinator && !$0.isDelivering && $0.text != nil
                && $0.source == source($0.question) && !released($0.question)
        }
    }
}
