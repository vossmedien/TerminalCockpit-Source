import CoreDomain
import Foundation

/// A ticket admitted for one delegation (TC#169). Unbound until the board slot writes the binding once the
/// worker's session exists; bound ones stay a while so `continues` finds its ticket without the board cache.
public struct BoardLeadReservation: Codable, Equatable, Sendable {
    public var delegationID: String
    public var reference: BoardIssueReference
    public var continuing: String?
    /// The lead's session to tell when the ticket cannot be bound; nil for an external request.
    public var lead: String?
    public var admittedAt: Date
    public var boundAt: Date?
    /// TC#355: nil for an implementation order; for an acceptance order the accepted delegations whose
    /// binding it replaces, so the board slot binds with `BoardStartRule.acceptance` as admitted.
    public var acceptance: [String]?

    public init(
        delegationID: String, reference: BoardIssueReference, continuing: String? = nil, lead: String? = nil,
        admittedAt: Date, boundAt: Date? = nil, acceptance: [String]? = nil,
    ) {
        self.delegationID = delegationID
        self.reference = reference
        self.continuing = continuing
        self.lead = lead
        self.admittedAt = admittedAt
        self.boundAt = boundAt
        self.acceptance = acceptance
    }

    /// The rule its binding is written with (TC#169, TC#202 late binding, TC#355 acceptance).
    public var bindingRule: BoardStartRule {
        if bindsLate {
            return .late
        }
        return acceptance.map { .acceptance(continuing: continuing, releases: Set($0)) }
            ?? .lead(continuing: continuing)
    }
}

/// What the delegation's receipt says about its worker, without the inbox type.
public enum BoardLeadStartState: Equatable, Sendable {
    case waiting
    case started(sessionID: String)
    /// Declined, failed to start, or ended without a session: nothing to bind.
    case gone
    /// Start state unknown: nothing is bound, the lead is told.
    case unclear
}

/// The durable book of admitted tickets. A missing or broken file reads as an empty book.
public struct BoardLeadReservations: Codable, Equatable, Sendable {
    public private(set) var entries: [BoardLeadReservation]
    /// Delegations admitted with "kein Ticket": a request rebuilt without its fields (dependency wait) keeps it.
    public private(set) var waived: [String]?
    /// An unstarted reservation (approval still open) holds its ticket at most this long.
    public static let waitLimit: TimeInterval = 86400
    /// Grace window after `markBound` during which a freshly bound ticket still counts against WIP
    /// if the cached board snapshot has not mirrored its move to "In Arbeit" yet (TC#312).
    public static let boundMirrorGrace: TimeInterval = 30
    public static let keptBound = 200

    public init(entries: [BoardLeadReservation] = []) {
        self.entries = entries
    }

    /// One ticket whatever the repository's spelling: the allowlist is lowercase, the board says `nameWithOwner`.
    public static func same(_ lhs: BoardIssueReference, _ rhs: BoardIssueReference) -> Bool {
        lhs.number == rhs.number && lhs.repository.lowercased() == rhs.repository.lowercased()
    }

    public mutating func noteWaiver(_ delegationID: String) {
        waived = Array(((waived ?? []).filter { $0 != delegationID } + [delegationID]).suffix(Self.keptBound))
    }

    /// The admission of a delegation not bound yet, or nil.
    public func pending(_ delegationID: String) -> BoardLeadReservation? {
        entries.last { $0.delegationID == delegationID && $0.boundAt == nil }
    }

    /// All unbound reservations of a multi-ticket wave delegation (0..N).
    public func pendingWave(_ delegationID: String) -> [BoardLeadReservation] {
        entries.filter { $0.delegationID == delegationID && $0.boundAt == nil }
    }

    public static func decoded(from data: Data?) -> BoardLeadReservations {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.flatMap { try? decoder.decode(BoardLeadReservations.self, from: $0) } ?? BoardLeadReservations()
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// Unbound reservations of other delegations on this ticket; the continued delegation is no holder.
    public func holders(
        of reference: BoardIssueReference, for delegationID: String, continuing: String?,
    ) -> [BoardLeadReservation] {
        entries.filter {
            Self.same($0.reference, reference) && $0.boundAt == nil && $0.delegationID != delegationID
                && $0.delegationID != continuing
        }
    }

    /// Reserves the ticket for `reservation`, replacing an earlier entry of the same delegation; a remaining
    /// holder refuses it (a second parallel order on one ticket).
    public mutating func reserve(_ reservation: BoardLeadReservation) throws {
        try reserveWave([reservation])
    }

    /// Atomically reserves all tickets of a wave for one delegation. If any ticket is already held by another
    /// delegation, throws without modifying the book (no partial wave admission).
    public mutating func reserveWave(_ reservations: [BoardLeadReservation]) throws {
        guard let first = reservations.first else { return }
        for reservation in reservations {
            if let holder = holders(
                of: reservation.reference, for: reservation.delegationID, continuing: reservation.continuing,
            ).first {
                let held = BoardWorkBinding(delegationID: holder.delegationID, sessionID: "")
                throw BoardTicketRefusal(BoardLeadTicket.text(
                    of: .alreadyBound(held),
                    reference: reservation.reference,
                ))
            }
        }
        entries.removeAll { $0.delegationID == first.delegationID }
        entries.append(contentsOf: reservations)
    }

    public mutating func release(_ delegationID: String) {
        entries.removeAll { $0.delegationID == delegationID && $0.boundAt == nil }
    }

    public mutating func release(_ delegationID: String, reference: BoardIssueReference) {
        entries.removeAll {
            $0.delegationID == delegationID && Self.same($0.reference, reference) && $0.boundAt == nil
        }
    }

    /// TC#355: an acceptance order's admission found `released`, an accepted implementation order, bound to
    /// `reference`; the board slot writes the new binding over it.
    public mutating func noteRelease(_ released: String, by delegationID: String, reference: BoardIssueReference) {
        for index in entries.indices where entries[index].delegationID == delegationID
            && Self.same(entries[index].reference, reference) && entries[index].acceptance != nil
            && entries[index].acceptance?.contains(released) == false {
            entries[index].acceptance?.append(released)
        }
    }

    public mutating func markBound(_ delegationID: String, at date: Date) {
        for index in entries.indices where entries[index].delegationID == delegationID {
            entries[index].boundAt = date
        }
        pruneBoundHistory()
    }

    public mutating func markBound(_ delegationID: String, reference: BoardIssueReference, at date: Date) {
        for index in entries.indices
            where entries[index].delegationID == delegationID && Self.same(entries[index].reference, reference) {
            entries[index].boundAt = date
        }
        pruneBoundHistory()
    }

    private mutating func pruneBoundHistory() {
        let bound = entries.filter { $0.boundAt != nil }
            .sorted { ($0.boundAt ?? .distantPast) > ($1.boundAt ?? .distantPast) }
        let dropped = Set(bound.dropFirst(Self.keptBound).map(\.delegationID))
        entries.removeAll { dropped.contains($0.delegationID) }
    }

    /// The ticket a delegation reserved or bound, for its continuation.
    public func ticket(of delegationID: String) -> BoardIssueReference? {
        entries.last { $0.delegationID == delegationID }?.reference
    }

    /// All tickets a wave delegation reserved or bound, in admission order.
    public func tickets(of delegationID: String) -> [BoardIssueReference] {
        entries.filter { $0.delegationID == delegationID }.map(\.reference)
    }

    /// Reservations in `repository` that occupy a WIP slot not yet mirrored as "In Arbeit" in `items`:
    /// every unbound reservation, plus freshly bound ones (`boundAt` at or after `snapshotAt - grace`)
    /// whose ticket still sits in "Bereit" (or is absent) in that older snapshot (TC#312).
    public func unmirroredReferences(
        repository: String, items: [BoardItem], snapshotAt: Date? = nil,
    ) -> [BoardIssueReference] {
        let repo = repository.lowercased()
        let cutoff = snapshotAt?.addingTimeInterval(-Self.boundMirrorGrace)
        return entries.compactMap { entry in
            guard entry.reference.repository.lowercased() == repo else { return nil }
            let item = items.first { Self.same($0.reference, entry.reference) }
            guard item?.column != .inArbeit else { return nil }
            if entry.boundAt == nil {
                return entry.reference
            }
            guard let boundAt = entry.boundAt, let cutoff, boundAt >= cutoff,
                  item == nil || item?.column == .bereit else { return nil }
            return entry.reference
        }
    }

    /// Unmirrored reservations plus reservations on idle in-work tickets, deduplicated by issue.
    public func reservedElsewhere(
        repository: String, excluding reference: BoardIssueReference, items: [BoardItem],
        snapshotAt: Date? = nil, idle: Set<String> = [],
    ) -> Int {
        countedReservationReferences(
            repository: repository, excluding: reference, items: items, snapshotAt: snapshotAt, idle: idle,
        ).count
    }

    /// TC#312 unmirrored reservations combined with the idle-worker reservation case from TC#282.
    func countedReservationReferences(
        repository: String, excluding reference: BoardIssueReference, items: [BoardItem],
        snapshotAt: Date?, idle: Set<String>,
    ) -> [BoardIssueReference] {
        let repo = repository.lowercased()
        let cutoff = snapshotAt?.addingTimeInterval(-Self.boundMirrorGrace)
        var result: [BoardIssueReference] = []
        for entry in entries where entry.reference.repository.lowercased() == repo
            && !Self.same(entry.reference, reference) {
            let item = items.first { Self.same($0.reference, entry.reference) }
            let eligible: Bool = if entry.boundAt == nil {
                true
            } else if let boundAt = entry.boundAt, let cutoff, boundAt >= cutoff {
                item == nil || item?.column == .bereit || item.map {
                    BoardWIPLimits.inWorkWithoutSlot($0, idle: idle) && $0.binding?.delegationID != entry.delegationID
                } ?? false
            } else {
                false
            }
            guard eligible, !BoardWIPLimits.reservationAddsNothing(entry, items: items, idle: idle) else { continue }
            if !result.contains(where: { Self.same($0, entry.reference) }) {
                result.append(entry.reference)
            }
        }
        return result
    }

    public enum Step: Equatable, Sendable {
        case bind(BoardWorkBinding)
        case keep
        /// Remove the reservation; a notice names why for the lead.
        case drop(notice: String?)
    }

    public static func step(
        for reservation: BoardLeadReservation, state: BoardLeadStartState?, now: Date,
    ) -> Step {
        switch state {
        case let .started(session)?:
            return .bind(BoardWorkBinding(delegationID: reservation.delegationID, sessionID: session))
        case .gone?:
            return .drop(notice: nil)
        case .unclear?:
            return .drop(notice: "Startzustand unklar (unknown); nichts gebunden.")
        case .waiting?, nil:
            guard now.timeIntervalSince(reservation.admittedAt) > waitLimit else { return .keep }
            return .drop(notice: "Der Worker ist nach 24 h noch nicht gestartet; nichts gebunden.")
        }
    }
}
