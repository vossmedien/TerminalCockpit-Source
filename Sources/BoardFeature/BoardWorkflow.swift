import CoreDomain
import Foundation

/// TC#169: which issue a `cockpit_delegate` binds, and the refusal texts naming field, escape and section.
public enum BoardLeadTicket {
    /// Nil: an unbound start. A continuation takes its predecessor's ticket (`predecessors`, decision 3); a named
    /// issue keeps `continues` in its rule, so a binding of exactly that predecessor does not refuse it.
    /// `requireTicket` (a bound lead in a board project) refuses a request with neither `ticket` nor its waiver.
    public static func target(
        issue: Int?, waiver: String?, continues: String?, predecessors: [BoardIssueReference], repository: String,
        items: [BoardItem], requireTicket: Bool,
    ) throws -> (reference: BoardIssueReference, rule: BoardStartRule)? {
        if let previous = continues, let last = predecessors.last {
            // A wave predecessor holds several tickets; a named issue continues whichever of them it is.
            guard let issue else { return (last, .lead(continuing: previous)) }
            let named = BoardIssueReference(repository: repository, number: issue)
            guard let predecessor = predecessors.last(where: { BoardLeadReservations.same($0, named) }) else {
                let held = predecessors.map(\.text).joined(separator: ", ")
                throw BoardTicketRefusal("continues \(previous) ist an \(held) gebunden, nicht an #\(issue).")
            }
            return (predecessor, .lead(continuing: previous))
        }
        if let issue {
            // The board's own spelling of the repository, so cache and reservations see one reference.
            let listed = items.first {
                $0.reference.repository.lowercased() == repository.lowercased() && $0.reference.number == issue
            }
            let reference = listed?.reference ?? BoardIssueReference(repository: repository, number: issue)
            return (reference, .lead(continuing: continues))
        }
        guard requireTicket, waiver == nil else { return nil }
        throw BoardTicketRefusal(missingText(repository: repository))
    }

    /// A predecessor bound to one ticket.
    public static func target(
        issue: Int?, waiver: String?, continues: String?, predecessor: BoardIssueReference?, repository: String,
        items: [BoardItem], requireTicket: Bool,
    ) throws -> (reference: BoardIssueReference, rule: BoardStartRule)? {
        try target(
            issue: issue, waiver: waiver, continues: continues, predecessors: predecessor.map { [$0] } ?? [],
            repository: repository, items: items, requireTicket: requireTicket,
        )
    }

    /// Every ticket the continued delegation reserved or was bound to, in admission order: the book first (all
    /// tickets of a wave), else the board's bindings of that delegation.
    public static func predecessors(
        of continuing: String?, book: BoardLeadReservations, items: [BoardItem],
    ) -> [BoardIssueReference] {
        guard let continuing else { return [] }
        let booked = book.tickets(of: continuing)
        return booked.isEmpty ? items.filter { $0.binding?.delegationID == continuing }.map(\.reference) : booked
    }

    public static func missingText(repository: String) -> String {
        "Kein Board-Ticket: Das Repo \(repository) hängt am Board, ein Lead-Auftrag braucht das Feld „ticket“ mit "
            + "der Issue-Nummer (z. B. ticket: \"42\"). Arbeit ohne Ticket nennt ausdrücklich „kein Ticket: <Grund>“ "
            + "(Board-Pflege, Recherche, Retro)."
    }

    public static let noBoardText =
        "Das Feld „ticket“ gilt nur in Projekten, deren Repo am Board hängt; "
            + "hier lass „ticket“ weg oder nenne ausdrücklich „kein Ticket: <Grund>“."

    public static func text(of refusal: BoardStartRefusal, reference: BoardIssueReference) -> String {
        switch refusal {
        case let .notReady(column):
            "Ticket \(reference.text) steht in „\(column.rawValue)“; gebunden startet nur „Briefing“ oder „Bereit“"
                + (column == .umgesetzt ? "; eine Abnahme-, Journey- oder Integrationswelle nennt "
                    + "execution_mode: acceptance." : ".")
        case let .alreadyBound(binding):
            "Ticket \(reference.text) ist schon an Auftrag \(binding.delegationID) gebunden; ein zweiter paralleler "
                + "Umsetzungsauftrag startet nicht. Setzt du dessen Arbeit fort, nenne "
                + "continues: \(binding.delegationID); ist er abgenommen, startet eine Abnahme-, Journey- oder "
                + "Integrationswelle mit execution_mode: acceptance."
        case .causeMissing:
            "Ticket \(reference.text): " + BoardReopenCause.missingText
        case let .briefingIncomplete(missing):
            "Ticket \(reference.text): " + (BoardBriefing.refusal(missing: missing) ?? "")
        case let .openSubIssues(count):
            "Ticket \(reference.text): Eltern-Issue hat noch \(count) offene Sub-Issues; "
                + "zuerst die Sub-Issues abarbeiten."
        }
    }
}

/// TC#202: a lead's `cockpit_delegate` never continues its own delegation, so a reservation that does is a late
/// binding: a delegation that ran without a ticket binds one after its lead's decision, with `BoardStartRule.late`.
public extension BoardLeadReservation {
    var bindsLate: Bool {
        continuing == delegationID
    }
}

public extension BoardLeadReservations {
    /// Why `item` may not be bound late to `delegationID`, or nil. The delegation keeps one ticket (book or board),
    /// another delegation's reservation or binding refuses, column and briefing follow `BoardStartRule.late`, and
    /// `limit` counts as at a start (§9.4, `BoardWIPLimits.counts`); an "In Arbeit" item is not counted twice.
    func lateRefusal(
        _ item: BoardItem, body: String?, delegationID: String, items: [BoardItem], limit: Int,
        idle: Set<String> = [],
    ) -> String? {
        let reference = item.reference
        // The book misses click starts and bindings it no longer keeps; the board names them.
        let boardHeld = items.first { $0.binding?.delegationID == delegationID }?.reference
        if let held = ticket(of: delegationID) ?? boardHeld, !Self.same(held, reference) {
            return BoardLeadTicket.otherTicketText(delegationID, held: held)
        }
        if let holder = holders(of: reference, for: delegationID, continuing: nil).first {
            let held = BoardWorkBinding(delegationID: holder.delegationID, sessionID: "")
            return BoardLeadTicket.lateText(of: .alreadyBound(held), reference: reference)
        }
        guard item.binding?.delegationID != delegationID else { return nil }
        if let refusal = BoardStartRule.late.refusal(for: item, body: body) {
            return BoardLeadTicket.lateText(of: refusal, reference: reference)
        }
        guard item.column != .inArbeit else { return nil }
        let repository = reference.repository.lowercased()
        let running = items.count {
            $0.reference.repository.lowercased() == repository && BoardWIPLimits.counts($0, idle: idle)
        } + reservedElsewhere(repository: repository, excluding: reference, items: items, idle: idle)
        guard case let .wait(reason) = BoardWIPLimits.decide(inProgressInProject: running, projectLimit: limit)
        else { return nil }
        return "Ticket \(reference.text): " + reason.text
    }

    /// Reserves `reference` for the board slot's late binding; nothing to do when the delegation already holds it.
    mutating func reserveLate(
        _ reference: BoardIssueReference, delegationID: String, lead: String?, at date: Date,
    ) throws {
        if let held = ticket(of: delegationID) {
            guard Self.same(held, reference) else {
                throw BoardTicketRefusal(BoardLeadTicket.otherTicketText(delegationID, held: held))
            }
            return
        }
        try reserve(BoardLeadReservation(
            delegationID: delegationID, reference: reference, continuing: delegationID, lead: lead, admittedAt: date,
        ))
    }
}

public extension BoardLeadTicket {
    /// A late binding's refusal (TC#202): no `continues` to name, since nothing starts.
    static func lateText(of refusal: BoardStartRefusal, reference: BoardIssueReference) -> String {
        switch refusal {
        case let .notReady(column):
            "Ticket \(reference.text) steht in „\(column.rawValue)“; nachträglich bindet nur „Briefing“, „Bereit“ "
                + "oder ein ungebundenes „In Arbeit“."
        case let .alreadyBound(binding):
            "Ticket \(reference.text) gehört schon zu Auftrag \(binding.delegationID); nachträglich bindet nur ein "
                + "Ticket ohne fremde Bindung."
        default: text(of: refusal, reference: reference)
        }
    }

    static func otherTicketText(_ delegationID: String, held: BoardIssueReference) -> String {
        "Auftrag \(delegationID) ist schon an Ticket \(held.text) gebunden."
    }
}

/// The cockpit's two board writes: starting a ready item and following the evidence.
public struct BoardWorkflow: Sendable {
    let board: any BoardPort
    let reviewPeriod: TimeInterval

    public init(board: any BoardPort, reviewPeriod: TimeInterval = BoardStatusDerivation.defaultReviewPeriod) {
        self.board = board
        self.reviewPeriod = reviewPeriod
    }

    /// Only a `Bereit` item without binding starts; the started delegation's binding is written with
    /// `In Arbeit`. A stale write re-reads and keeps the binding, it never starts a second delegation.
    public func start(
        _ reference: BoardIssueReference, delegations: any BoardDelegationStarting,
    ) async throws -> BoardItem {
        try await start(reference, body: nil, rule: .click, delegations: delegations)
    }

    /// The one start for click and lead (TC#169): the rule decides, then the started delegation's binding
    /// and `In Arbeit` are written together.
    public func start(
        _ reference: BoardIssueReference, body: String?, rule: BoardStartRule,
        delegations: any BoardDelegationStarting,
    ) async throws -> BoardItem {
        let item = try await board.item(reference)
        if let refusal = rule.refusal(for: item, body: body) {
            throw refusal
        }
        let binding = try await delegations.startDelegation(for: item)
        // A binding that appeared while the delegation started (another start) is never overwritten.
        var held: BoardWorkBinding?
        let written = try await update(reference) { current in
            held = nil // a stale write runs the change again
            if let other = current.binding, other != binding, other.delegationID != rule.continuing,
               !rule.releases.contains(other.delegationID) {
                held = other
                return nil
            }
            var started = current
            started.column = Self.startColumn(of: current, rule: rule)
            started.binding = binding
            return started
        }
        if let held {
            throw BoardStartRefusal.alreadyBound(held)
        }
        return written
    }

    /// TC#301: continuing a ticket whose source acceptance is done ("Umgesetzt" or label `umgesetzt`) keeps it in
    /// "Umgesetzt", so the continuation's acceptance ends where the first one did and holds no WIP slot.
    static func startColumn(of item: BoardItem, rule: BoardStartRule) -> BoardColumn {
        if rule.keepsColumn {
            return item.column
        }
        let continues = rule.continuing != nil && item.binding?.delegationID == rule.continuing
        return continues && (item.column == .umgesetzt || item.isDelivered) ? .umgesetzt : .inArbeit
    }

    /// Writes the derived column and evidence fields; a reset or a close without feedback gets its
    /// comment naming the missing proof.
    @discardableResult
    public func sync(
        _ reference: BoardIssueReference, evidence: BoardEvidence, now: Date = Date(),
    ) async throws -> BoardItem {
        var comment: String?
        let written = try await update(reference) { current in
            let (next, derivation) = BoardStatusDerivation.updated(
                current, evidence: evidence, now: now, reviewPeriod: reviewPeriod,
            )
            comment = derivation.column == current.column ? nil : derivation.comment
            return next == current ? nil : next
        }
        if let comment {
            try await board.comment(on: reference, text: comment)
        }
        return written
    }

    /// Board plan §9.2: a stale write reads again and retries once instead of overwriting.
    func update(
        _ reference: BoardIssueReference, _ change: (BoardItem) -> BoardItem?,
    ) async throws -> BoardItem {
        var attempt = 0
        while true {
            let current = try await board.item(reference)
            guard let next = change(current) else { return current }
            do {
                return try await board.write(next, expectedRevision: current.revision)
            } catch BoardPortError.staleRevision where attempt == 0 {
                attempt += 1
            }
        }
    }
}
