import Foundation

public struct InboxAnswerDelivery: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Queued again: the next attempt is due at `nextAttemptAt`.
        case waiting
        /// The question closed; the answer goes to its session as a Cockpit message (`noteIntentID`).
        case note
    }

    public var state: State
    /// When the answer first had to wait.
    public var since: Date
    /// Attempts made so far.
    public var attempts: Int
    public var nextAttemptAt: Date
    /// Why it waits, in the user's words.
    public var reason: String?
    public var noteIntentID: String?

    public init(
        state: State, since: Date, attempts: Int, nextAttemptAt: Date, reason: String? = nil,
        noteIntentID: String? = nil,
    ) {
        self.state = state
        self.since = since
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.reason = reason
        self.noteIntentID = noteIntentID
    }
}

/// What one attempt to deliver an inbox answer found.
public enum InboxAnswerAttempt: Equatable, Sendable {
    /// The session took the answer for its question.
    case delivered
    case kept(String)
    /// Nothing was typed: the session is busy, its dialog not readable, its question is not recognized
    /// again yet after a start, or an input request of the session holds notes (`InboxAnswerRoute.holdNote`).
    case notReady(String)
    /// Nothing was typed, for a reason that may not pass by itself (a dialog that takes no free text,
    /// a message stuck in the input box): it waits, but gives up after `stuckLimit` attempts.
    case stuck(String)
    /// The answered question is no longer open (answered, changed, closed): the answer becomes a note.
    case questionClosed
    case noteQueued(intentID: String, questionOpen: Bool = false)
    /// Cannot be delivered and must not be retried (session gone, no right, words partly typed).
    case failed(String)
}

/// The next step for an answer after an attempt.
public enum InboxAnswerStep: Equatable, Sendable {
    case done(String?)
    case kept(String)
    case wait(InboxAnswerDelivery)
    case trackNote(InboxAnswerDelivery)
    case fail(String)
}

public enum InboxAnswerPolicy {
    public static let firstRetry: TimeInterval = 20
    public static let longestRetry: TimeInterval = 120
    /// About half an hour of retries for a stuck answer (20 s, 40 s, 80 s, then every two minutes); within one
    /// app run `deliveryLimit` ends it first.
    public static let stuckLimit = 15
    public static let deliveryLimit: TimeInterval = 15 * 60
    public static let noteLimit: TimeInterval = 60 * 60

    /// However often the app restarts, an answer ends at the latest this long after its entry.
    public static let absoluteLimit: TimeInterval = 24 * 60 * 60

    /// When an answer's deadline starts: its first wait (or entry) or this run's start, whichever came later,
    /// so an answer the app was not running for gets its full time after a start; never so late that the
    /// answer outlives `absoluteLimit` after `queuedAt`.
    public static func deadlineAnchor(since: Date, runStartedAt: Date, queuedAt: Date? = nil) -> Date {
        let anchor = max(since, runStartedAt)
        guard let queuedAt else { return anchor }
        return min(anchor, queuedAt.addingTimeInterval(absoluteLimit - deliveryLimit))
    }

    public static func isOverdue(anchor: Date, limit: TimeInterval = deliveryLimit, now: Date) -> Bool {
        now.timeIntervalSince(anchor) >= limit
    }

    /// 20 s, 40 s, 80 s, then every two minutes, up to `deliveryLimit` (`waitingSince`).
    public static func retryDelay(attempts: Int) -> TimeInterval {
        let doubled = firstRetry * pow(2, Double(max(0, min(attempts - 1, 8))))
        return min(longestRetry, doubled)
    }

    /// `waitingSince`: the anchor of the answer's deadline (`deadlineAnchor`); nil keeps it waiting by time.
    public static func step(
        after attempt: InboxAnswerAttempt, previous: InboxAnswerDelivery?, now: Date, waitingSince: Date? = nil,
    ) -> InboxAnswerStep {
        let attempts = (previous?.attempts ?? 0) + 1
        // A first wait counts from the deadline's anchor, so its first attempt does not restart the deadline.
        let since = previous?.since ?? waitingSince.map { min($0, now) } ?? now
        let overdue = waitingSince.map { isOverdue(anchor: $0, now: now) } ?? false
        switch attempt {
        case .delivered:
            return .done(previous?.state == .note ? notedText : nil)
        case let .kept(open):
            return .kept(keptText(open))
        case let .notReady(reason):
            guard !overdue else { return .fail(reason + " " + timedOutText) }
            return .wait(.init(
                state: .waiting, since: since, attempts: attempts,
                nextAttemptAt: now.addingTimeInterval(retryDelay(attempts: attempts)), reason: reason,
            ))
        case let .stuck(reason):
            guard attempts < stuckLimit else { return .fail(reason + " " + gaveUpText(attempts)) }
            return step(after: .notReady(reason), previous: previous, now: now, waitingSince: waitingSince)
        case .questionClosed:
            // Handing the note over is the next attempt's work, due at once; closed again while the
            // question is still listed (answered a moment ago), it waits like any other retry.
            let again = previous?.reason == closedText
            // The first hand-over is due at once; only a question closed again and again runs out of time.
            guard !(again && overdue) else { return .fail(closedText + " " + timedOutText) }
            return .wait(.init(
                state: .waiting, since: since, attempts: attempts,
                nextAttemptAt: again ? now.addingTimeInterval(retryDelay(attempts: attempts)) : now,
                reason: closedText,
            ))
        case let .noteQueued(intent, questionOpen):
            return .trackNote(.init(
                state: .note, since: since, attempts: attempts, nextAttemptAt: now,
                reason: questionOpen ? openNoteText : closedText, noteIntentID: intent,
            ))
        case let .failed(reason):
            return .fail(reason)
        }
    }

    /// The receipt's detail while the answer waits: why, since when and how often it was tried.
    public static func waitingDetail(_ delivery: InboxAnswerDelivery) -> String {
        let since = delivery.since.formatted(.iso8601)
        let reason = delivery.reason.map { $0 + " " } ?? ""
        return switch delivery.state {
        case .waiting: "Wartet auf Zustellung: \(reason)(Versuch \(delivery.attempts), seit \(since))"
        case .note: "Als Cockpit-Mitteilung an die Session unterwegs: \(reason)(seit \(since))"
        }
    }

    /// A pick kept for one of several questions: what is open, and that nothing went to the session yet.
    public static func keptText(_ open: String) -> String {
        let remaining = open.isEmpty ? nil : open.hasSuffix(".") ? open : open + "."
        return [
            "Gemerkt, noch nicht zugestellt.", remaining,
            "Die Antwort geht an die Session, sobald jede Frage eine Auswahl hat.",
        ].compactMap(\.self).joined(separator: " ")
    }

    static func gaveUpText(_ attempts: Int) -> String {
        "Nach \(attempts) Versuchen aufgegeben; die Antwort wurde nicht zugestellt."
    }

    public static let timedOutText = "Seit über \(Int(deliveryLimit / 60)) Minuten nicht zustellbar; aufgegeben, "
        + "die Antwort wurde nicht zugestellt. Bitte erneut senden oder in der Session antworten."
    public static let noteExpiredText = "Die Mitteilung lag über \(Int(noteLimit / 60)) Minuten unangenommen im "
        + "Eingabejournal der Session und wurde zurückgezogen; die Antwort wurde nicht zugestellt. Bitte erneut senden."
    public static let closedText = "Die Rückfrage ist nicht mehr offen; "
        + "die Antwort geht als Mitteilung an die Session."
    public static let openNoteText = "Die Antwort geht als Mitteilung an die Session und gilt, sobald sie "
        + "sie annimmt."
    public static let notedText = "Die Rückfrage war geschlossen; "
        + "die Antwort wurde der Session als Mitteilung zugestellt."
}

public extension InboxDecisionDesk {
    func followNote(_ request: InboxActionRequest, delivery: InboxAnswerDelivery) throws {
        try write(request.id, to: Self.claimName(request.id), exclusive: true)
        try trackNote(
            InboxActionReceipt(request: request, phase: .queued, detail: nil, updatedAt: Date()),
            delivery: delivery,
        )
    }
}
