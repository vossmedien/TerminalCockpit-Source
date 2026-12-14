import CoreDomain
import Foundation

public enum BoardWIPDecision: Equatable, Sendable {
    case start
    /// The issue stays in `Bereit` and shows this reason in the queue.
    case wait(reason: BoardWIPReason)
}

public enum BoardWIPReason: Equatable, Sendable {
    case projectLimit(limit: Int)
    case accountLimit(limit: Int)

    public var text: String {
        switch self {
        case let .projectLimit(limit): "Projekt-Limit erreicht (\(limit) Issues gleichzeitig in „In Arbeit“)"
        case let .accountLimit(limit): "Konto- bzw. Kontingent-Limit erreicht (\(limit) gleichzeitig)"
        }
    }
}

/// Board plan §9.4. The account limit comes from quota/reserve settings (ADR 0057) and is passed in;
/// the plan names no default for it. The project limit is the user's setting (decision of
/// 9 November 2026: four per project, adjustable), read through `BoardWIPLimitSettings`.
public enum BoardWIPLimits {
    public static let defaultProjectLimit = 4
    /// What the setting accepts; a stored value outside is clamped into it.
    public static let projectLimitRange = 1 ... 8

    /// Only "In Arbeit" takes a slot: "Umgesetzt" waits for the journey and "Abgenommen" is done (TC#216).
    public static func counts(_ column: BoardColumn) -> Bool {
        column == .inArbeit
    }

    /// The one rule every WIP count uses: an item in a counting column with a worker that still works on it.
    /// Not counted: a delivered ticket (label `umgesetzt`, TC#277), one without binding, and one whose bound
    /// delegation is in `idle` (TC#282: reported, stopped, ended, declined; `holdsSlot`). `idle` holds the
    /// lowercased delegation IDs the board slot found without an active worker; empty counts every binding.
    public static func counts(_ item: BoardItem, idle: Set<String> = []) -> Bool {
        guard counts(item.column), !item.isDelivered, let binding = item.binding else { return false }
        return !idle.contains(binding.delegationID.lowercased())
    }

    /// A receipt that is not there yet holds the slot this long after the binding was written (one board slot):
    /// right after a launch the receipt may lag the board.
    public static let missingReceiptGrace: TimeInterval = 60

    /// TC#282: whether the worker bound to a ticket in "In Arbeit" still takes a slot. Only a running or
    /// forwarded delegation does, and one without receipt during `missingReceiptGrace` after `boundSince`
    /// (unknown: it holds). A report, a stop, an end or a refusal leaves the ticket where the evidence puts it,
    /// but frees its slot: no limit hangs on a lead decision still to come.
    public static func holdsSlot(_ fact: BoardWorkerFact, boundSince: Date?, now: Date) -> Bool {
        switch fact {
        case .running, .forwarded: true
        case .missing: boundSince.map { now.timeIntervalSince($0) < missingReceiptGrace } ?? true
        case .reported, .declined, .ended: false
        }
    }

    /// The tickets in work that take no slot because of `idle` or a missing binding, not delivered: a
    /// reservation on one of them counts (a continuation takes its place), unlike one on a delivered ticket.
    static func inWorkWithoutSlot(_ item: BoardItem, idle: Set<String>) -> Bool {
        item.column == .inArbeit && !item.isDelivered && !counts(item, idle: idle)
    }

    /// An unbound reservation takes no slot of its own on a ticket "In Arbeit" already counts (or a delivered one
    /// there, TC#277), and as a continuation on a ticket in "Umgesetzt" (TC#301 keeps it there). On a ticket in
    /// work whose own slot is free it counts once (TC#282).
    static func reservationAddsNothing(_ entry: BoardLeadReservation, items: [BoardItem], idle: Set<String>) -> Bool {
        items.contains { item in
            BoardLeadReservations.same(item.reference, entry.reference)
                && (item.column == .inArbeit && !inWorkWithoutSlot(item, idle: idle)
                    || entry.continuing != nil && item.column == .umgesetzt)
        }
    }

    public static func clampedProjectLimit(_ value: Int) -> Int {
        min(max(value, projectLimitRange.lowerBound), projectLimitRange.upperBound)
    }

    public static func decide(
        inProgressInProject: Int, projectLimit: Int = defaultProjectLimit,
        inProgressOnAccount: Int = 0, accountLimit: Int? = nil,
    ) -> BoardWIPDecision {
        if inProgressInProject >= projectLimit {
            return .wait(reason: .projectLimit(limit: projectLimit))
        }
        if let accountLimit, inProgressOnAccount >= accountLimit {
            return .wait(reason: .accountLimit(limit: accountLimit))
        }
        return .start
    }

    /// Most numbers the project-limit refusal names; more end in "…" (lead decision of 03.12.2026, TC#201).
    public static let namedTicketsLimit = 8

    /// The project-limit refusal naming the tickets that took the slots (TC#201): leads listed the whole
    /// board to find them. Starts with `BoardWIPReason.projectLimit(limit:).text`, which `BoardReadyHold`
    /// compares.
    public static func projectLimitText(limit: Int, tickets: [Int]) -> String {
        let reason = BoardWIPReason.projectLimit(limit: limit).text
        guard !tickets.isEmpty else { return reason }
        var named = tickets.prefix(namedTicketsLimit).map { "#\($0)" }
        if tickets.count > namedTicketsLimit {
            named.append("…")
        }
        return reason + ": " + named.joined(separator: ", ")
    }

    /// The occupancy an escalation names (TC#255): how many of the limit's slots hold work, and which tickets.
    public static func occupancy(running: [Int], limit: Int) -> String {
        let text = "Belegung \(running.count) von \(limit)"
        guard !running.isEmpty else { return text }
        var named = running.prefix(namedTicketsLimit).map { "#\($0)" }
        if running.count > namedTicketsLimit {
            named.append("…")
        }
        return text + ": " + named.joined(separator: ", ")
    }

    /// The tickets a start counts against the project limit: active in-work tickets, unmirrored TC#312
    /// reservations, TC#282 reservations on idle in-work tickets, and in-flight starts, each ticket once.
    public static func countedTickets(
        repository: String, excluding reference: BoardIssueReference, items: [BoardItem],
        reservations: BoardLeadReservations, inFlight: Set<BoardIssueReference> = [],
        snapshotAt: Date? = nil, idle: Set<String> = [],
    ) -> [Int] {
        let repo = repository.lowercased()
        let working = items.filter { $0.reference.repository.lowercased() == repo && counts($0, idle: idle) }
            .map(\.reference)
        let deliveredInWork = items.filter { $0.column == .inArbeit && $0.isDelivered }.map(\.reference)
        let reserved = reservations.countedReservationReferences(
            repository: repo, excluding: reference, items: items, snapshotAt: snapshotAt, idle: idle,
        )
        let starting = inFlight.filter { ticket in
            ticket.repository.lowercased() == repo
                && !deliveredInWork.contains { BoardLeadReservations.same($0, ticket) }
        }
        let tickets = (working + reserved + starting).filter { !BoardLeadReservations.same($0, reference) }
        return Set(tickets.map(\.number)).sorted()
    }

    /// Active WIP slots for a project: tickets sharing one wave `delegationID` count as **1 slot** instead
    /// of N slots, so a 3-6 ticket wave is not artificially blocked by the default WIP limit of 4.
    /// Single-ticket delegations keep a 1:1 slot count.
    public static func countedSlots(
        repository: String, excluding excluded: Set<Int> = [], items: [BoardItem],
        reservations: BoardLeadReservations, inFlight: Set<BoardIssueReference> = [],
        snapshotAt: Date? = nil, idle: Set<String> = [],
    ) -> Int {
        let repo = repository.lowercased()
        var slotKeys: Set<String> = []
        var trackedNumbers: Set<Int> = []
        for item in items where item.reference.repository.lowercased() == repo
            && !excluded.contains(item.reference.number) && counts(item, idle: idle) {
            trackedNumbers.insert(item.reference.number)
            if let delegationID = item.binding?.delegationID.lowercased(), !delegationID.isEmpty {
                slotKeys.insert("del:" + delegationID)
            } else {
                slotKeys.insert("num:\(item.reference.number)")
            }
        }
        let cutoff = snapshotAt?.addingTimeInterval(-BoardLeadReservations.boundMirrorGrace)
        for entry in reservations.entries where entry.reference.repository.lowercased() == repo
            && !excluded.contains(entry.reference.number) {
            let item = items.first { BoardLeadReservations.same($0.reference, entry.reference) }
            let eligible: Bool = if entry.boundAt == nil {
                true
            } else if let boundAt = entry.boundAt, let cutoff, boundAt >= cutoff {
                item == nil || item?.column == .bereit || item.map {
                    inWorkWithoutSlot($0, idle: idle) && $0.binding?.delegationID != entry.delegationID
                } ?? false
            } else {
                false
            }
            guard eligible, !reservationAddsNothing(entry, items: items, idle: idle) else { continue }
            trackedNumbers.insert(entry.reference.number)
            slotKeys.insert("del:" + entry.delegationID.lowercased())
        }
        let deliveredInWork = Set(
            items.filter { $0.reference.repository.lowercased() == repo && $0.column == .inArbeit && $0.isDelivered }
                .map(\.reference.number),
        )
        for ticket in inFlight where ticket.repository.lowercased() == repo
            && !excluded.contains(ticket.number)
            && !trackedNumbers.contains(ticket.number)
            && !deliveredInWork.contains(ticket.number) {
            slotKeys.insert("num:\(ticket.number)")
        }
        return slotKeys.count
    }
}

/// The stored project limits: one standard for every project and an optional value per repository
/// (`owner/name`, compared without case). The single source the start check and the overview read.
public struct BoardWIPLimitSettings: Codable, Equatable, Sendable {
    public private(set) var standardLimit: Int
    public private(set) var projectLimits: [String: Int]

    public init(standardLimit: Int = BoardWIPLimits.defaultProjectLimit, projectLimits: [String: Int] = [:]) {
        self.standardLimit = BoardWIPLimits.clampedProjectLimit(standardLimit)
        self.projectLimits = [:]
        for (repository, limit) in projectLimits {
            setLimit(limit, forRepository: repository)
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let standard = try container.decodeIfPresent(Int.self, forKey: .standardLimit)
        let projects = try container.decodeIfPresent([String: Int].self, forKey: .projectLimits)
        self.init(standardLimit: standard ?? BoardWIPLimits.defaultProjectLimit, projectLimits: projects ?? [:])
    }

    /// The limit that holds for this repository: its own value, else the standard.
    public func limit(forRepository repository: String) -> Int {
        projectLimits[Self.key(repository)] ?? standardLimit
    }

    public func hasOwnLimit(forRepository repository: String) -> Bool {
        projectLimits[Self.key(repository)] != nil
    }

    public mutating func setStandardLimit(_ limit: Int) {
        standardLimit = BoardWIPLimits.clampedProjectLimit(limit)
    }

    /// Sets the repository's own value; nil returns it to the standard.
    public mutating func setLimit(_ limit: Int?, forRepository repository: String) {
        projectLimits[Self.key(repository)] = limit.map(BoardWIPLimits.clampedProjectLimit)
    }

    /// Migration of a stored value: nothing stored (an installation from before the setting) or an
    /// unreadable value yields the standard of four; `needsWrite` says the result should be stored.
    public static func migrated(from stored: Data?) -> (settings: BoardWIPLimitSettings, needsWrite: Bool) {
        guard let stored, let settings = try? JSONDecoder().decode(Self.self, from: stored) else {
            return (BoardWIPLimitSettings(), true)
        }
        return (settings, false)
    }

    static func key(_ repository: String) -> String {
        repository.lowercased()
    }

    private enum CodingKeys: String, CodingKey {
        case standardLimit, projectLimits
    }
}
