import CoreDomain
import Foundation

/// TC#188, point 1: a closed issue is done, whoever closed it (worker, lead, user, `gh`). Closing is the one
/// proof the board takes without evidence fields; any open column then moves to "Erledigt". TC#223: an issue in
/// "Umgesetzt" (closed by its merge) waits for its journey to set "Abgenommen" and keeps its column.
public enum BoardClosedIssue {
    public static func comment(from column: BoardColumn) -> String {
        "Issue geschlossen: Status „\(column.rawValue)“ → „\(BoardColumn.erledigt.rawValue)“."
    }
}

/// TC#188, point 2: what became of the worker a ticket in "In Arbeit" is bound to, as the receipt says.
public enum BoardWorkerFact: Equatable, Sendable {
    /// Received, approved, started or unknown: the worker is meant to run.
    case running
    /// The worker reported once; `stopEnd` when a stop wrote the report for it.
    case reported(DelegationOutcome, stopEnd: Bool)
    /// Handed to the project's lead, who decides.
    case forwarded
    case declined
    /// The session is gone without a report, or it never took its brief.
    case ended
    /// No receipt for the delegation.
    case missing
}

/// The lead's newest decision on the delegation a ticket is bound to (TC#282), as housekeeping reads it.
public enum BoardLeadVerdict: Equatable, Sendable {
    case accepted
    /// Accepted with `delivery_not_applicable` for the commit: nothing to deliver (an analysis).
    case acceptedWithoutCommit
    case changesRequested
}

/// A ticket loses its worker when the worker ended, was stopped or refused without a successful report; it
/// goes back to "Bereit" without binding, so it no longer holds the project limit, and its lead hears of it.
/// A successful report keeps the ticket: the evidence moves it on, and the lead decides.
public enum BoardWorkerLoss {
    /// Nil while the worker still holds the ticket; otherwise why it does not. Only the receipt decides: right
    /// after a launch no tile is open yet, and a running or unreadable receipt never releases a ticket.
    public static func reason(_ fact: BoardWorkerFact) -> String? {
        switch fact {
        case .running, .missing, .forwarded, .reported(.success, _): nil
        case .reported(_, stopEnd: true): "Worker gestoppt, bevor er ein Ergebnis meldete"
        case let .reported(outcome, _): "Worker meldete „\(outcome.rawValue)“"
        case .declined: "Start des Workers abgelehnt"
        case .ended: "Worker-Session beendet ohne Bericht"
        }
    }

    /// TC#282: after a successful report the lead's decision frees the ticket once the worker's tile is closed:
    /// `changesRequested` (the next start gets the decision as briefing, TC#41) and an acceptance without commit
    /// (an analysis, `delivery_not_applicable`). An acceptance with commit goes on by its evidence, and a report
    /// without decision keeps the ticket (it takes no slot, `BoardWIPLimits.holdsSlot`). Other losses as
    /// `reason(_:)`.
    public static func reason(
        _ fact: BoardWorkerFact, verdict: BoardLeadVerdict?, tileOpen: Bool, orphaned: Bool = false,
    ) -> String? {
        if let reason = reason(fact) {
            return reason
        }
        if case .reported(.success, _) = fact, !tileOpen, let verdict {
            switch verdict {
            case .changesRequested: return "Lead verlangte Änderungen (changesRequested)"
            case .acceptedWithoutCommit: return "Analyse abgenommen (accepted ohne Commit)"
            case .accepted: return nil
            }
        }
        guard orphaned, !tileOpen else { return nil }
        switch fact {
        case .missing: return "Delegations-Beleg fehlt, keine aktive Worker-Session"
        case .running: return "Worker-Session nicht mehr offen"
        default: return nil
        }
    }

    public static func comment(delegationID: String, reason: String) -> String {
        "Status zurückgesetzt: „\(BoardColumn.inArbeit.rawValue)“ → „\(BoardColumn.bereit.rawValue)“. "
            + "Der gebundene Worker (Auftrag \(delegationID)) arbeitet nicht mehr: \(reason). "
            + "Das Ticket wartet auf einen neuen Start durch den Lead."
    }

    /// The event the ticket's lead gets (the orchestrator without a lead).
    public static func leadText(_ reference: BoardIssueReference, delegationID: String, reason: String) -> String {
        "Board: \(reference.text) ist zurück in „\(BoardColumn.bereit.rawValue)“ (\(reason), Auftrag "
            + "\(delegationID)). Bitte neu starten oder den Grund im Ticket vermerken."
    }
}

/// TC#188, point 2, and TC#255: a "Bereit" ticket nobody started within `period` is escalated with the reason it
/// lies there: first to its project lead, then, when the lead did not act within `leadGrace` or there is no lead,
/// into the orchestrator's inbox. When a slot of the project limit is free, the overdue ticket that waits longest
/// starts (the user's priority first): the one exception to "nothing starts on its own" (board plan §9).
/// TC#344: an unstaffed ticket in "Briefing" or "Zugeordnet" escalates the same way (projectx #918/#920 lay there
/// for a day while their lead waited); only a "Bereit" ticket ever starts on its own.
public enum BoardReadyEscalation {
    public static let defaultPeriod: TimeInterval = 24 * 60 * 60
    /// How long the lead has to act on the note before the orchestrator's inbox hears of the ticket.
    public static let leadGrace: TimeInterval = 15 * 60
    /// A tried automatic start that did not take is tried again after this.
    public static let startRetry: TimeInterval = 15 * 60
    /// The label a lead sets for a ticket the user asked to have first; "wiedereroeffnet" (the user's
    /// "noch kaputt") counts the same.
    public static let userPriorityLabel = "prioritaet:nutzer"

    public enum Stage: String, Codable, Sendable {
        case lead, inbox
    }

    /// When the item last changed on the board (the project item's `updatedAt`, the revision's second part).
    public static func readySince(_ item: BoardItem) -> Date? {
        let parts = item.revision.split(separator: "|")
        guard parts.count == 2 else { return nil }
        return ISO8601DateFormatter().date(from: String(parts[1]))
    }

    /// The columns whose unbound tickets wait for their lead to brief or start them.
    public static let unstaffedColumns: Set<BoardColumn> = [.zugeordnet, .briefing, .bereit]

    public static func overdue(
        _ items: [BoardItem], now: Date, period: TimeInterval = defaultPeriod,
    ) -> [BoardItem] {
        items.filter { item in
            unstaffedColumns.contains(item.column) && item.binding == nil
                && item.blockReason == nil // TC#358: any waiting reason (`grund:kein-worker`, `bedingung`, …)
                && (readySince(item).map { now.timeIntervalSince($0) >= period } ?? false)
        }
    }

    public static func hasUserPriority(_ item: BoardItem) -> Bool {
        item.isReopened || item.labels.contains(userPriorityLabel)
    }

    /// The order tickets start and are named in: the user's priority first, then the longest wait, then the
    /// lower number. Never the newest first.
    public static func ordered(_ items: [BoardItem]) -> [BoardItem] {
        // Each date is parsed once, not once per comparison (2111: 117 main-thread samples in this sort, #356).
        items.map { (item: $0, hasPriority: hasUserPriority($0), since: readySince($0) ?? .distantFuture) }
            .sorted { lhs, rhs in
                if lhs.hasPriority != rhs.hasPriority {
                    return lhs.hasPriority
                }
                if lhs.since != rhs.since {
                    return lhs.since < rhs.since
                }
                return lhs.item.reference.number < rhs.item.reference.number
            }
            .map(\.item)
    }

    /// Per repository the overdue ticket that starts now: the first in `ordered` that `refusal` (the start
    /// button's own check: free slot, no global STOP, no lead's reservation) lets start. `pending` names a ticket
    /// whose start still runs or was tried within `startRetry`: its repository waits, since the board does not
    /// count the slot yet and a second start would pass the limit. `done` passes over a ticket whose start was
    /// refused in this ready period. One per repository and pass; younger tickets never start.
    public static func starts(
        _ items: [BoardItem], now: Date, refusal: (BoardItem) -> String?,
        pending: (BoardItem) -> Bool = { _ in false }, done: (BoardItem) -> Bool = { _ in false },
    ) -> [BoardItem] {
        let candidates = ordered(overdue(items, now: now)).filter { $0.column == .bereit }
        var repositories = Set(candidates.filter(pending).map { $0.reference.repository.lowercased() })
        var picked: [BoardItem] = []
        for item in candidates {
            let repository = item.reference.repository.lowercased()
            guard !repositories.contains(repository), !done(item), refusal(item) == nil else { continue }
            repositories.insert(repository)
            picked.append(item)
        }
        return picked
    }

    /// The reason an overdue ticket lies there: the start check's `start` for "Bereit"; a ticket before it waits
    /// for its briefing, whatever the start check says.
    public static func unstaffedReason(_ item: BoardItem, start: String) -> String {
        guard item.column != .bereit else { return start }
        return "Unbesetzt in „\(item.column.rawValue)“, Briefing fehlt oder ist unvollständig. Briefing ins Issue "
            + "schreiben, dann cockpit_board_set ticket=\(item.reference.text) status=Bereit"
    }

    /// `startRefused` (TC#358): the automatic start was tried and refused for `reason`; the comment then does
    /// not promise a start at the next free slot.
    public static func comment(for item: BoardItem, reason: String, startRefused: Bool = false) -> String {
        let start = if item.column != .bereit {
            "erst ab „Bereit“ startet es."
        } else if startRefused {
            "der automatische Start wurde mit diesem Grund abgelehnt; es startet erst, wenn er behoben ist."
        } else {
            "beim nächsten freien Platz startet es zuerst."
        }
        return "Liegt seit über \(Int(defaultPeriod / 3600)) Stunden in „\(item.column.rawValue)“ ohne Worker. "
            + "Grund: \(unstaffedReason(item, start: reason))\nEskaliert an den Projektlead, ohne Handlung an die "
            + "Orchestrator-Inbox; " + start
    }

    public static func leadText(_ overdue: [(item: BoardItem, reason: String)], occupancy: String) -> String {
        "Board: \(overdue.count) Ticket(s) liegen über \(Int(defaultPeriod / 3600)) Stunden unbesetzt ohne Start "
            + "(\(occupancy)). Bitte briefen, starten, Platz freigeben oder den Grund im Ticket vermerken; ohne "
            + "Handlung in \(Int(leadGrace / 60)) Minuten folgt ein Eintrag in der Orchestrator-Inbox:\n"
            + lines(overdue)
    }

    public static func inboxTitle(_ repository: String) -> String {
        "Board: unbesetzt über \(Int(defaultPeriod / 3600)) h ohne Start · \(repository)"
    }

    public static func inboxBody(_ overdue: [(item: BoardItem, reason: String)], occupancy: String) -> String {
        "Kein Start und keine Handlung des Projektleads. \(occupancy).\n" + lines(overdue)
            + "\n\nHandlungsweg: fehlendes Briefing ergänzen lassen, Platz in „\(BoardColumn.inArbeit.rawValue)“ "
            + "freigeben oder das Projekt-Limit anpassen; beim nächsten freien Platz startet das am längsten "
            + "wartende „\(BoardColumn.bereit.rawValue)“-Ticket zuerst."
    }

    private static func lines(_ overdue: [(item: BoardItem, reason: String)]) -> String {
        overdue.map { entry in
            "- \(entry.item.reference.text) („\(entry.item.column.rawValue)“): "
                + unstaffedReason(entry.item, start: entry.reason)
        }.joined(separator: "\n")
    }
}

/// Which escalation stage each overdue ticket reached, keyed by ticket and the time it became ready: each
/// stage is said once (dedupe), also over restarts; a ticket that leaves "Bereit" and comes back escalates anew.
public struct BoardReadyEscalationLedger: Codable, Equatable, Sendable {
    public private(set) var leadAt: [String: Date] = [:]
    public private(set) var inboxAt: [String: Date] = [:]

    public init() {}

    /// The stage this ticket is due for now, nil when there is none (yet).
    public func due(_ key: String, hasLead: Bool, now: Date) -> BoardReadyEscalation.Stage? {
        guard inboxAt[key] == nil else { return nil }
        guard let told = leadAt[key] else { return hasLead ? .lead : .inbox }
        return now.timeIntervalSince(told) >= BoardReadyEscalation.leadGrace ? .inbox : nil
    }

    public mutating func record(_ stage: BoardReadyEscalation.Stage, for key: String, at now: Date) {
        switch stage {
        case .lead: leadAt[key] = now
        case .inbox: inboxAt[key] = now
        }
    }

    /// Keeps only the keys of tickets still overdue.
    public mutating func retain(_ keys: Set<String>) {
        leadAt = leadAt.filter { keys.contains($0.key) }
        inboxAt = inboxAt.filter { keys.contains($0.key) }
    }
}

public extension BoardWorkflow {
    /// Moves a closed issue to "Erledigt" with a comment; an item done or in "Umgesetzt" is not written.
    @discardableResult
    func closeOut(_ reference: BoardIssueReference) async throws -> BoardItem {
        var from: BoardColumn?
        let written = try await update(reference) { current in
            from = nil
            guard !current.column.isDone, current.column != .umgesetzt else { return nil }
            from = current.column
            var done = current
            done.column = .erledigt
            return done
        }
        // The move stands; a comment that fails is not worth undoing it (the column says it all).
        if let from {
            try? await board.comment(on: reference, text: BoardClosedIssue.comment(from: from))
        }
        return written
    }

    /// Returns a ticket in "In Arbeit" still bound to `binding` to "Bereit" without binding and comments why.
    /// Nil when the board holds something else meanwhile (another binding, another column) or the ticket is
    /// delivered (label `umgesetzt`, TC#223: it waits only for its journey): nothing written. `keepBinding`
    /// (TC#282, a release after the lead's decision) leaves the binding in "Bereit": the next start reads the
    /// decision as briefing (TC#41), and the ticket is no overdue unbound one that starts by itself.
    @discardableResult
    func releaseLostWorker(
        _ reference: BoardIssueReference, binding: BoardWorkBinding, reason: String, keepBinding: Bool = false,
    ) async throws -> BoardItem? {
        var released = false
        let written = try await update(reference) { current in
            released = false
            guard current.column == .inArbeit, current.binding == binding, !current.isDelivered else { return nil }
            released = true
            var ready = current
            ready.column = .bereit
            ready.binding = keepBinding ? current.binding : nil
            return ready
        }
        guard released else { return nil }
        // The release stands even when the comment fails: the caller still tells the lead, who reads the reason.
        try? await board.comment(
            on: reference, text: BoardWorkerLoss.comment(delegationID: binding.delegationID, reason: reason),
        )
        return written
    }
}
