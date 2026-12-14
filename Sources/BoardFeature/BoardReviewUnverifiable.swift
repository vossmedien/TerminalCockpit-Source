import CoreDomain
import Foundation

public enum BoardReviewUnverifiable {
    public enum Progress: String, Codable, Sendable {
        case requestedReproduction, askedUser
    }

    public enum Action: Equatable, Sendable {
        case requestReproduction(String), askUser(String)
    }

    public enum Verdict: Equatable, Sendable {
        case changesRequested([String]), accepted
    }

    /// One done ticket verdict as the inbox desk keeps it: request ID, creation time in whole seconds and the
    /// desk's entry sequence (nil in receipts written before it).
    public struct Entry: Equatable, Sendable {
        public let id: String
        public let createdAt: Date
        public let sequence: Int?
        public let verdict: Verdict

        public init(id: String, createdAt: Date, sequence: Int?, verdict: Verdict) {
            self.id = id
            self.createdAt = createdAt
            self.sequence = sequence
            self.verdict = verdict
        }
    }

    /// The verdicts of one ticket and revision in the order the lead handed them in: by the desk's entry
    /// sequence. Receipts written before it came first and sort by their whole-second time; within one second
    /// their order is lost, and an acceptance counts as the later one.
    public static func chronological(_ entries: [Entry]) -> [Verdict] {
        func legacyKey(_ entry: Entry) -> (Date, Int, String) {
            (entry.createdAt, entry.verdict == .accepted ? 1 : 0, entry.id)
        }
        return entries.sorted { lhs, rhs in
            switch (lhs.sequence, rhs.sequence) {
            case let (left?, right?): left < right
            case (nil, .some): true
            case (.some, nil): false
            case (nil, nil): legacyKey(lhs) < legacyKey(rhs)
            }
        }.map(\.verdict)
    }

    /// Verdicts for one candidate arrive in chronological order. Acceptance supersedes older failures.
    public static func actions(for verdicts: [Verdict], after progress: Progress? = nil) -> [Action] {
        guard progress != .askedUser else { return [] }
        let start = verdicts.lastIndex(of: .accepted).map { $0 + 1 } ?? verdicts.startIndex
        let reasons = verdicts[start...].lazy.compactMap { verdict -> String? in
            guard case let .changesRequested(evidence) = verdict else { return nil }
            return reason(in: evidence)
        }.prefix(2)
        guard let first = reasons.first else { return [] }
        let followUp: [Action] = progress == nil ? [.requestReproduction(first)] : []
        guard let second = reasons.dropFirst().first else { return followUp }
        return followUp + [.askUser(second)]
    }

    private static func reason(in evidence: [String]) -> String? {
        let prefix = "Ergebnis: nicht prüfbar:"
        for entry in evidence {
            for line in entry.split(whereSeparator: \.isNewline) {
                let text = line.trimmingCharacters(in: .whitespaces)
                guard text.hasPrefix(prefix) else { continue }
                let reason = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if !reason.isEmpty {
                    return reason
                }
            }
        }
        return nil
    }

    public enum Option: String, CaseIterable, Equatable, Sendable {
        case retryReproduction = "Weiteren Reproduktionsweg versuchen"
        case leaveOpen = "Abnahme offenlassen"
    }

    public struct Target: Equatable, Sendable {
        public let ticket: String
        public let revision: String

        public init(ticket: String, revision: String) {
            self.ticket = ticket
            self.revision = revision
        }
    }

    public static let options: [String] = Option.allCases.map(\.rawValue)

    private static let inboxPrefix = "board-unverifiable|"

    /// The Inbox identity of the user's decision on one ticket and revision.
    public static func inboxID(for ticket: BoardIssueReference, revision: String) -> String {
        inboxPrefix + "\(ticket.text.lowercased())|\(revision)"
    }

    public static func isInboxEvent(_ eventID: String) -> Bool {
        eventID.hasPrefix(inboxPrefix)
    }

    public static func options(for eventID: String) -> [String] {
        isInboxEvent(eventID) ? options : []
    }

    public static func target(of eventID: String) -> Target? {
        guard isInboxEvent(eventID) else { return nil }
        let parts = eventID.dropFirst(inboxPrefix.count).split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return Target(ticket: String(parts[0]), revision: String(parts[1]))
    }

    public static func option(matching text: String) -> Option? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Option.allCases.first { $0.rawValue.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    /// Preserves the repository casing from the Inbox title when it matches the lowercased ID target.
    public static func displayTicket(title: String, fallback: String) -> String {
        let prefix = title.components(separatedBy: " · ").first ?? ""
        return prefix.caseInsensitiveCompare(fallback) == .orderedSame ? prefix : fallback
    }

    /// The tile an Inbox entry opens. The user's decision belongs to the project's current lead, so a lead change
    /// after publishing leads to the new tile; the source stored with the entry only when no lead resolves.
    public static func source<Session>(of eventID: String, currentLead: Session?, stored: Session?) -> Session? {
        isInboxEvent(eventID) ? currentLead ?? stored : stored
    }

    public static func leadMessage(for ticket: BoardIssueReference, revision: String, reason: String) -> String {
        """
        \(ticket.text) · \(revision.prefix(12)) · nicht prüfbar
        Gemeldetes Ereignis: „\(reason)“
        Stelle das Ereignis gezielt mit einer Test-Kachel her und halte den Beleg am Ticket fest.
        Falls es weiterhin nicht prüfbar ist, erfasse das zweite Urteil für dasselbe Ticket und dieselbe Revision.
        """
    }

    public static func userMessage(for ticket: BoardIssueReference, revision: String, reason: String) -> String {
        """
        \(ticket.text) · \(revision.prefix(12)) wurde zweimal als „nicht prüfbar“ bewertet.
        Zuletzt gemeldetes Ereignis: „\(reason)“
        Soll der Projektlead einen weiteren Reproduktionsweg versuchen oder soll die Abnahme offenbleiben?
        Wähle eine Option direkt auf dieser Karte.
        """
    }

    public enum AnswerValidation: Equatable, Sendable {
        case valid(target: Target, option: Option, message: String)
        case invalid(String)
    }

    /// Only the human user or an enabled external control agent may answer a user escalation (never a lead session).
    public static func callerAllowed(_ caller: String, externalAllowed: Bool) -> Bool {
        caller == "user" || (caller.hasPrefix("external:") && externalAllowed)
    }

    /// Validates an Inbox answer for an unverifiable decision; nil for any other Inbox event ID.
    public static func validateAnswer(eventID: String, title: String, text: String?) -> AnswerValidation? {
        guard let parsed = target(of: eventID) else { return nil }
        guard let chosen = option(matching: text ?? "") else {
            let valid = options.joined(separator: "“ oder „")
            return .invalid("Ungültige Option; erwartet wird „\(valid)“.")
        }
        let ticket = displayTicket(title: title, fallback: parsed.ticket)
        let message = leadAnswerMessage(ticket: ticket, revision: parsed.revision, option: chosen)
        return .valid(target: parsed, option: chosen, message: message)
    }

    /// Target lead for answering an unverifiable decision: when the project has a lead binding, only that
    /// current lead receives it (never a stale stored tile); stored is used only when no binding exists.
    public static func answerTarget<Session>(
        of eventID: String, hasLeadBinding: Bool, currentLead: Session?, stored: Session?,
    ) -> Session? {
        guard isInboxEvent(eventID) else { return stored }
        return source(of: eventID, currentLead: currentLead, stored: hasLeadBinding ? nil : stored)
    }

    public static func leadAnswerMessage(ticket: String, revision: String, option: Option) -> String {
        let guidance = switch option {
        case .retryReproduction:
            "Bitte versuche einen weiteren Reproduktionsweg für diesen Kandidaten."
        case .leaveOpen:
            "Die Abnahme für diesen Kandidaten bleibt vorerst offen."
        }
        return """
        Nutzerentscheidung zu „nicht prüfbar“:
        Ticket: \(ticket)
        Kandidat: \(revision)
        Entscheidung: \(option.rawValue)
        \(guidance)
        """
    }
}
