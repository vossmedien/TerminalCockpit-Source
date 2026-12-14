import CoreDomain
import Foundation

/// What the Cockpit entered into a session on its own, not for the user: YOLO's "ja" typed after a
/// yes/no question and the options it pressed. Claude and Codex record both like the user's own
/// typing, so a protected decision on record would count as answered by the next question YOLO
/// confirmed in the same session. They are told apart by session, text and time instead: the
/// Cockpit notes each entry before it goes in, and it lands within `landing` of that. Kept in
/// memory; after a restart the coordinator's re-judgement of an answered decision catches one.
public final class OrchestrationAutomaticInputs: @unchecked Sendable {
    public struct Entry: Equatable, Sendable {
        /// The text typed, nil for a pressed key.
        public let text: String?
        public let at: Date

        /// Whether `input` is this entry arriving in the session. A pressed key arrives as a dialog's
        /// answer: without text in Claude, as a question reply in Codex.
        func accounts(for input: OrchestrationUserTurn.Input) -> Bool {
            if let text {
                guard input.text.map(Self.normalized) == text else { return false }
            } else if let typed = input.text, !OrchestrationUserTurn.isQuestionReply(typed) {
                return false
            }
            let landing = text == nil ? OrchestrationAutomaticInputs.keyLanding : OrchestrationAutomaticInputs.landing
            return at.addingTimeInterval(-OrchestrationAutomaticInputs.clockSlack) <= input.at
                && input.since <= at.addingTimeInterval(landing)
        }

        static func normalized(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    public static let shared = OrchestrationAutomaticInputs()
    /// Typing waits up to five minutes for a free input (`CockpitSessionInputs.answerDeadline`).
    static let landing: TimeInterval = 6 * 60
    /// A pressed option is answered at once.
    static let keyLanding: TimeInterval = 60
    /// Runtimes date whole seconds.
    static let clockSlack: TimeInterval = 5
    static let limit = 16

    private let lock = NSLock()
    private var entries: [SessionID: [Entry]] = [:]

    public init() {}

    /// Notes an entry right before it goes in; `text` nil for a pressed key.
    public func note(_ text: String?, in session: SessionID, at date: Date = Date()) {
        lock.withLock {
            var noted = entries[session, default: []]
            noted.append(.init(text: text.map(Entry.normalized), at: date))
            entries[session] = Array(noted.suffix(Self.limit))
        }
    }

    /// An entry that did not go in after all is not the Cockpit's in the session's record.
    public func forget(_ text: String?, in session: SessionID) {
        lock.withLock {
            let normalized = text.map(Entry.normalized)
            guard let last = entries[session]?.lastIndex(where: { $0.text == normalized }) else { return }
            entries[session]?.remove(at: last)
        }
    }

    /// Oldest first.
    public func entries(for session: SessionID) -> [Entry] {
        lock.withLock { entries[session] ?? [] }
    }
}
