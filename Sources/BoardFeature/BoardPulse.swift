import CoreDomain
import Foundation

/// A finding of an existing watch about one ticket (a stalled or lost worker), handed to the pulse as data: the
/// watch keeps its own state and decides nothing here.
public struct BoardPulseSignal: Equatable, Sendable {
    public var reference: BoardIssueReference
    public var reason: String
    public var command: String
    /// Since when the finding holds; its age weighs the line.
    public var since: Date

    public init(reference: BoardIssueReference, reason: String, command: String, since: Date) {
        self.reference = reference
        self.reason = reason
        self.command = command
        self.since = since
    }
}

/// One line of the pulse: `HANDLUNG: #<n> <Grund> → <Befehl>`, or `GRUND:` for a waiting ticket whose block
/// reason the lead already set (only in the lead's wake).
public struct BoardPulseLine: Equatable, Sendable {
    public var reference: BoardIssueReference
    public var column: BoardColumn
    public var reason: String
    public var command: String?
    /// Impact: age in seconds × (1 + dependent tickets); the order of the lines.
    public var weight: Double

    public var text: String {
        guard let command else { return "GRUND: #\(reference.number) \(reason)" }
        return "HANDLUNG: #\(reference.number) \(reason) → \(command)"
    }
}

/// A read-only batch of open implemented tickets. `deliveredIn` enters only from the caller's verified evidence
/// map, never from the board's free-text field; no evidence keeps the batch visibly pending.
public struct BoardAcceptanceRound: Equatable, Sendable {
    public var repository: String
    public var deliveredIn: String?
    public var tickets: [BoardIssueReference]

    public var identity: String {
        ([repository.lowercased(), deliveredIn ?? "delivery-pending"]
            + tickets.map(\.text).map { $0.lowercased() }).joined(separator: "|")
    }

    /// Only propose a command for proven deliveries. Balance a long list across the usual 3–6 ticket waves.
    var pulseLines: [BoardPulseLine] {
        guard let first = tickets.first else { return [] }
        guard let deliveredIn else {
            let numbers = tickets.map { "#\($0.number)" }.joined(separator: ", ")
            return [
                BoardPulseLine(
                    reference: first, column: .umgesetzt, reason: "Liefernachweis für die Abnahme fehlt (\(numbers))",
                    command: nil, weight: 0,
                ),
            ]
        }
        let batches = (tickets.count + 5) / 6
        return (0 ..< batches).map { index in
            let start = index * tickets.count / batches
            let end = (index + 1) * tickets.count / batches
            let numbers = tickets[start ..< end].map { String($0.number) }.joined(separator: ", ")
            return BoardPulseLine(
                reference: tickets[start], column: .umgesetzt, reason: "Journey-Abnahme für \(deliveredIn)",
                command: "cockpit_delegate execution_mode=acceptance tickets=[\(numbers)]",
                weight: Double.greatestFiniteMagnitude,
            )
        }
    }
}

/// TC#229: the lead pulse, one derivation instead of separate watches. A ticket in „In Arbeit“ or „Abnahme“
/// without a block reason (`grund:<wert>`, `BoardLabel.blockReasons`) that has not changed for `threshold`, or
/// that a watch reports (`BoardPulseSignal`), becomes an action line with its next command; no line means
/// `RUHIG`. Work with a live worker only counts through a watch's finding. TC#344: an unstaffed ticket in
/// „Zugeordnet“, „Briefing“ or „Bereit“ (no binding, or a kept one without live worker) past the threshold is an
/// action as well: the lead briefs or starts it. Pure: the caller reads the board, the receipts and the setting.
public enum BoardPulse {
    public static let defaultThreshold: TimeInterval = 2 * 60 * 60
    /// The setting in minutes, also as a start argument (`-board.pulse.thresholdMinutes 2`).
    public static let thresholdKey = "board.pulse.thresholdMinutes"
    public static let quiet = "RUHIG"
    /// A large implemented backlog is due for an explicit lead acceptance round even before a delivery appears.
    public static let acceptanceBacklogThreshold = 15

    public static func threshold(minutes: Double) -> TimeInterval {
        minutes > 0 ? minutes * 60 : defaultThreshold
    }

    /// The pulse of `repository` (and its earlier names), most impact first; `live` the ids of open sessions,
    /// `dependents` how many tickets wait for a ticket.
    public static func lines(
        _ items: [BoardItem], repository: String, aliases: [String] = [], live: Set<String>,
        signals: [BoardPulseSignal] = [], dependents: [BoardIssueReference: Int] = [:], now: Date,
        threshold: TimeInterval = defaultThreshold, acceptanceReservations: [BoardLeadReservation] = [],
        confirmedDeliveries: [BoardIssueReference: String] = [:],
    ) -> [BoardPulseLine] {
        let names = Set(([repository] + aliases).map { $0.lowercased() })
        let live = Set(live.map { $0.lowercased() })
        let matching = items.filter { names.contains($0.reference.repository.lowercased()) }
        let stalled: [BoardPulseLine] = matching.compactMap { item in
            let pendingJourney = BoardJourneyPending.isOnlyReason(item)
            guard !item.isDelivered, item.blockReason == nil || pendingJourney else { return nil }
            let factor = Double(1 + max(0, dependents[item.reference] ?? 0))
            let staffed = item.binding.map { live.contains($0.sessionID.lowercased()) } == true
            if BoardReadyEscalation.unstaffedColumns.contains(item.column) {
                guard !staffed, let changed = lastChange(item), now.timeIntervalSince(changed) >= threshold
                else { return nil }
                return unstaffed(item, age: now.timeIntervalSince(changed), factor: factor, since: true)
            }
            guard [.inArbeit, .abnahme].contains(item.column) else { return nil }
            if pendingJourney {
                guard let changed = lastChange(item), now.timeIntervalSince(changed) >= threshold else { return nil }
                return BoardPulseLine(
                    reference: item.reference, column: item.column,
                    reason: "\(item.column.rawValue) wartet: \(BoardJourneyPending.reasonText)",
                    command: item.binding.map {
                        "cockpit_lead_decision delegation_id=\($0.delegationID) outcome=accepted (mit E2E-Zeile)"
                    },
                    weight: now.timeIntervalSince(changed) * factor,
                )
            }
            if let signal = signals.first(where: { $0.reference == item.reference }) {
                return BoardPulseLine(
                    reference: item.reference, column: item.column, reason: signal.reason, command: signal.command,
                    weight: max(0, now.timeIntervalSince(signal.since)) * factor,
                )
            }
            guard item.column != .inArbeit || !staffed else { return nil }
            guard let changed = lastChange(item), now.timeIntervalSince(changed) >= threshold else { return nil }
            return stale(item, age: now.timeIntervalSince(changed), factor: factor)
        }
        let acceptance: [BoardPulseLine] = acceptanceRounds(
            items, repository: repository, aliases: aliases, reservations: acceptanceReservations,
            confirmedDeliveries: confirmedDeliveries,
        ).flatMap(\.pulseLines)
        return (stalled + acceptance).sorted(by: before)
    }

    /// `reservations` is the caller-filtered active acceptance set. Its binding may be newer than the board
    /// snapshot, so neither the snapshot's binding nor retained reservation history participates here.
    public static func hasAcceptanceReservation(
        _ item: BoardItem, reservations: [BoardLeadReservation], aliases: [String] = [],
    ) -> Bool {
        let names = Set(([item.reference.repository] + aliases).map { $0.lowercased() })
        return reservations.contains {
            $0.acceptance != nil && $0.reference.number == item.reference.number
                && names.contains($0.reference.repository.lowercased())
        }
    }

    /// Groups each open, unblocked "Umgesetzt" ticket once by its recorded delivery. An active acceptance
    /// reservation suppresses that ticket; this only informs the existing board slot and never starts work.
    public static func acceptanceRounds(
        _ items: [BoardItem], repository: String, aliases: [String] = [],
        reservations: [BoardLeadReservation] = [], confirmedDeliveries: [BoardIssueReference: String] = [:],
        threshold: Int = acceptanceBacklogThreshold,
    ) -> [BoardAcceptanceRound] {
        let names = Set(([repository] + aliases).map { $0.lowercased() })
        var unique: [Int: BoardItem] = [:]
        var reserved = Set<Int>()
        for item in items where names.contains(item.reference.repository.lowercased())
            && item.column == .umgesetzt && !item.isClosed {
            guard item.blockReason == nil || BoardJourneyPending.isOnlyReason(item) else { continue }
            if hasAcceptanceReservation(item, reservations: reservations, aliases: [repository] + aliases) {
                reserved.insert(item.reference.number)
            }
            if unique[item.reference.number] == nil || confirmedDeliveries[item.reference] != nil {
                unique[item.reference.number] = item
            }
        }
        let eligible = unique.values.filter { !reserved.contains($0.reference.number) }
            .sorted { $0.reference.number < $1.reference.number }
        let groups = Dictionary(grouping: eligible) { item -> String? in
            guard let delivered = confirmedDeliveries[item.reference]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !delivered.isEmpty else { return nil }
            return delivered
        }
        return groups.compactMap { delivery, grouped -> BoardAcceptanceRound? in
            guard delivery != nil || eligible.count >= threshold else { return nil }
            return BoardAcceptanceRound(
                repository: repository, deliveredIn: delivery,
                tickets: grouped.map { BoardIssueReference(repository: repository, number: $0.reference.number) },
            )
        }.sorted { lhs, rhs in
            switch (lhs.deliveredIn, rhs.deliveredIn) {
            case (.some, nil): true
            case (nil, .some): false
            default: lhs.identity < rhs.identity
            }
        }
    }

    public static func text(_ lines: [BoardPulseLine]) -> String {
        lines.isEmpty ? quiet : lines.map(\.text).joined(separator: "\n")
    }

    /// The lead's wake: the pulse's lines, then one line for each other waiting ticket (a reason it carries is
    /// named, not acted on), so the wake says what to do instead of listing tickets.
    public static func wakeLines(waiting: [BoardItem], pulse: [BoardPulseLine], now: Date) -> [BoardPulseLine] {
        let covered = Set(pulse.map(\.reference))
        let rest = waiting.filter { !covered.contains($0.reference) }.map { item in
            let age = lastChange(item).map { max(0, now.timeIntervalSince($0)) } ?? 0
            if let reason = item.blockReason {
                let named = reason == BoardJourneyPending.value ? BoardJourneyPending.reasonText : reason
                return BoardPulseLine(
                    reference: item.reference, column: item.column,
                    reason: "\(item.column.rawValue) wartet: \(named)", command: nil, weight: age,
                )
            }
            return switch item.column {
            case .inArbeit, .abnahme: stale(item, age: age, factor: 1)
            default: unstaffed(item, age: age, factor: 1, since: false)
            }
        }
        return pulse + rest.sorted(by: before)
    }

    /// A ticket waiting for its lead: „Bereit“ to start, any column before it to brief.
    private static func unstaffed(_ item: BoardItem, age: TimeInterval, factor: Double, since: Bool) -> BoardPulseLine {
        let suffix = since ? " seit \(duration(age))" : ""
        let (reason, command) = item.column == .bereit
            ? ("Bereit ohne Worker" + suffix, "cockpit_delegate ticket=\(item.reference.text)")
            : (
                "\(item.column.rawValue) " + (since ? "unbesetzt" : "ohne Briefing") + suffix,
                "Briefing ins Issue schreiben, dann cockpit_board_set ticket=\(item.reference.text) status=Bereit",
            )
        return BoardPulseLine(
            reference: item.reference, column: item.column, reason: reason, command: command, weight: age * factor,
        )
    }

    private static let isoStyle = Date.ISO8601FormatStyle()

    /// The later of the issue's and the board item's last change (`revision` is both, `|`-separated).
    public static func lastChange(_ item: BoardItem) -> Date? {
        item.revision.split(separator: "|").compactMap { try? isoStyle.parse(String($0)) }.max()
    }

    private static func stale(_ item: BoardItem, age: TimeInterval, factor: Double) -> BoardPulseLine {
        let since = "seit \(duration(age))"
        let repository = item.reference.repository, number = item.reference.number
        let (reason, command) = switch (item.column, item.binding) {
        case let (.abnahme, binding?):
            (
                "Abnahme ohne Grund \(since)",
                "cockpit_lead_decision delegation_id=\(binding.delegationID) outcome=accepted|changesRequested",
            )
        case (.abnahme, nil):
            ("Abnahme ohne Grund \(since)", "gh issue edit \(number) -R \(repository) --add-label grund:<wert>")
        default:
            ("In Arbeit ohne laufenden Worker \(since)", "cockpit_delegate ticket=\(item.reference.text)")
        }
        return BoardPulseLine(
            reference: item.reference, column: item.column, reason: reason, command: command, weight: age * factor,
        )
    }

    private static func duration(_ age: TimeInterval) -> String {
        age >= 3600 ? "\(Int(age / 3600)) h" : "\(max(0, Int(age / 60))) min"
    }

    /// Most impact first; on a tie „Abnahme“ before „In Arbeit“, then by number.
    private static func before(_ lhs: BoardPulseLine, _ rhs: BoardPulseLine) -> Bool {
        if lhs.weight != rhs.weight {
            return lhs.weight > rhs.weight
        }
        let left = lhs.column == .abnahme ? 0 : 1, right = rhs.column == .abnahme ? 0 : 1
        return left != right ? left < right : lhs.reference.number < rhs.reference.number
    }
}
