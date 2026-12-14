import CoreDomain
import Foundation

/// What the watch remembers per repository between board slots; kept over restarts, so a restart neither wakes
/// the lead again before its pause nor restarts the count of wakes without activity.
public struct BoardLeadWatchState: Codable, Equatable, Sendable {
    /// The waiting tickets (lowercased references) the lead was last woken for, and when.
    public var wokenTickets: [String]?
    public var wokenAt: Date?
    /// Since when tickets wait without any worker running.
    public var idleSince: Date?
    /// The waiting tickets the user notice last went out for, and when.
    public var alarmedTickets: [String]?
    public var alarmedAt: Date?
    /// Wakes since the last activity; at `BoardLeadWatch.noticeAfterWakes` the user is told instead.
    public var wakeCount: Int?
    /// The waiting tickets with their column as seen last pass (`owner/repo#12=Bereit`): one gone or moved is
    /// activity.
    public var seenColumns: [String]?
    /// The project's activity marker last pass (delegations and lead decisions); a change is activity.
    public var activity: String?
    /// When activity was last seen; the next wake follows `wakePause` after it.
    public var activeAt: Date?

    public init(
        wokenTickets: [String]? = nil, wokenAt: Date? = nil, idleSince: Date? = nil, alarmedTickets: [String]? = nil,
        alarmedAt: Date? = nil,
    ) {
        self.wokenTickets = wokenTickets
        self.wokenAt = wokenAt
        self.idleSince = idleSince
        self.alarmedTickets = alarmedTickets
        self.alarmedAt = alarmedAt
    }
}

/// One pass of the watch: the state to keep and whether to wake the lead or give the user the notice.
public struct BoardLeadWatchStep: Equatable, Sendable {
    public var state: BoardLeadWatchState
    public var wake: Bool
    public var alarm: Bool
}

/// TC#196, part 2: open tickets are always staffed. When a project's repository has tickets waiting for its lead
/// (`waiting`) and none of its workers runs, the lead is woken, and again every `wakePause` while nothing happens.
/// Activity — a ticket moved or gone, a new delegation or lead decision in the project (the caller's activity
/// marker) — resets the count, and the next wake follows `wakePause` after it. After `noticeAfterWakes` wakes
/// without activity the user gets exactly one notice instead of a further wake; another only for a new ticket
/// state (a ticket not in the noticed set), which starts a new round of wakes. A running worker or no waiting
/// ticket ends the idle period.
public enum BoardLeadWatch {
    public static let wakePause: TimeInterval = 10 * 60
    public static let noticeAfterWakes = 3
    /// A delivery wave is useful context, but it cannot crowd out stalled, blocked or unstaffed work.
    private static let acceptanceWakeLineLimit = 3
    private static let wakeLineLimit = 12

    /// The repository's open tickets that wait for its lead, ordered by number; `aliases` are earlier names of a
    /// renamed repository (the listing carries the current one), `live` the ids of the open sessions.
    public static func waiting(
        _ items: [BoardItem], repository: String, aliases: [String] = [], live: Set<String> = [],
    ) -> [BoardItem] {
        let names = Set(([repository] + aliases).map { $0.lowercased() })
        let live = Set(live.map { $0.lowercased() })
        return items.filter { names.contains($0.reference.repository.lowercased()) && waits($0, live: live) }
            .sorted { $0.reference.number < $1.reference.number }
    }

    /// Whether only the lead can move the ticket on: brief, start, restart or accept it.
    /// TC#260/TC#279/TC#317: delivered, closed, or block-reasoned (`grund:*`) items never wait for staffing.
    static func waits(_ item: BoardItem, live: Set<String>) -> Bool {
        let blocked = item.blockReason != nil
            || item.labels.contains(where: { $0.lowercased().hasPrefix(BoardLabel.blockReasonPrefix) })
        // TC#388: waiting for the E2E line is the one block reason the lead still acts on.
        if item.isDelivered || item.isClosed || (blocked && !BoardJourneyPending.isOnlyReason(item)) {
            return false
        }
        return switch item.column {
        case .eingang, .zugeordnet, .briefing, .bereit: item.binding == nil
        // The worker delivered its evidence; acceptance, integration and delivery are the lead's to move on.
        case .abnahme: true
        // A worker that no longer lives cannot finish it; the lead restarts or releases it.
        case .inArbeit: item.binding.map { !live.contains($0.sessionID.lowercased()) } ?? true
        // „Bitte prüfen“ is the user's own check of the delivered candidate: only the user's verdict
        // („Passt“ or „Noch kaputt“) moves it, the lead cannot, so waking the lead for it would only repeat.
        // „Wartet auf dich“ waits for the user as well, „Erledigt“ for nobody. TC#216: „Umgesetzt“ and
        // „Abgenommen“ take the place of „Bitte prüfen“ and „Erledigt“; an unknown option is never started.
        case .bittePruefen, .umgesetzt, .wartetAufDich, .erledigt, .abgenommen, .unbekannt: false
        }
    }

    /// The ticket state: which tickets wait, whatever waiting column they are in.
    public static func tickets(_ waiting: [BoardItem]) -> [String] {
        Set(waiting.map { $0.reference.text.lowercased() }).sorted()
    }

    static func columns(_ waiting: [BoardItem]) -> [String] {
        Set(waiting.map { "\($0.reference.text.lowercased())=\($0.column.rawValue)" }).sorted()
    }

    public static func step(
        _ state: BoardLeadWatchState, waiting: [BoardItem], workerRunning: Bool, activity: String? = nil,
        now: Date, wakePause: TimeInterval = wakePause, noticeAfterWakes: Int = noticeAfterWakes,
    ) -> BoardLeadWatchStep {
        guard !waiting.isEmpty else {
            return BoardLeadWatchStep(state: BoardLeadWatchState(), wake: false, alarm: false)
        }
        guard !workerRunning else { return busy(state, now: now) }
        let current = tickets(waiting), seen = columns(waiting)
        var next = state
        next.idleSince = state.idleSince ?? now
        next.seenColumns = seen
        next.activity = activity
        // Only against an earlier pass: the first one has nothing to compare.
        let observed = state.seenColumns != nil
        let moved = !Set(state.seenColumns ?? []).isSubset(of: Set(seen))
        if observed, moved || activity != state.activity {
            next.wakeCount = 0
            next.activeAt = now
        }
        var count = next.wakeCount ?? 0
        let newSinceNotice = state.alarmedTickets.map { hasNew(current, since: $0) } ?? true
        // A new ticket state after the notice starts one new round of wakes: a ticket neither noticed nor woken
        // for yet (wakes after activity may have used up the count since the notice).
        if count >= noticeAfterWakes, state.alarmedAt != nil, newSinceNotice,
           hasNew(current, since: state.wokenTickets) {
            count = 0
        }
        let last = [state.wokenAt, next.activeAt, state.alarmedAt].compactMap(\.self).max()
        let rested = last.map { now.timeIntervalSince($0) >= wakePause } ?? true
        var wake = false, alarm = false
        if rested, count < noticeAfterWakes {
            wake = true
            count += 1
            next.wokenTickets = current
            next.wokenAt = now
        } else if rested, newSinceNotice {
            alarm = true
            next.alarmedTickets = current
            next.alarmedAt = now
        }
        next.wakeCount = count
        return BoardLeadWatchStep(state: next, wake: wake, alarm: alarm)
    }

    /// A running worker (or a stop) is activity: it ends the idle period and resets the count, the next wake
    /// follows `wakePause` after it, and the notice given for these tickets stays given.
    private static func busy(_ state: BoardLeadWatchState, now: Date) -> BoardLeadWatchStep {
        var busy = BoardLeadWatchState(alarmedTickets: state.alarmedTickets, alarmedAt: state.alarmedAt)
        busy.wakeCount = 0
        busy.activeAt = now
        return BoardLeadWatchStep(state: busy, wake: false, alarm: false)
    }

    private static func hasNew(_ current: [String], since earlier: [String]?) -> Bool {
        !Set(current).isSubset(of: Set(earlier ?? []))
    }

    /// The event the lead gets; it names tickets and columns only, no issue content. TC#229: with the pulse's
    /// `lines` (`BoardPulse.wakeLines`) it carries one action line with the next command per ticket instead of
    /// the ticket list.
    public static func wakeText(repository: String, waiting: [BoardItem], lines: [BoardPulseLine] = []) -> String {
        "[Cockpit] Board: \(repository) hat \(waiting.count) offene(s) Ticket(s) ohne laufenden Worker:\n"
            + list(waiting, lines: lines)
            + "\nBitte besetzen: Briefing schreiben bzw. per cockpit_delegate mit ticket starten, in „Abnahme“ "
            + "entscheiden, integrieren und liefern; wartet ein Ticket auf den Nutzer, nach „Wartet auf dich“ "
            + "setzen. Steht ein Ticket aus gutem Grund, das Label grund:<wert> setzen (cockpit_board_pulse)."
    }

    public static func alarmText(
        repository: String, waiting: [BoardItem], idleSince: Date, now: Date, wakes: Int = noticeAfterWakes,
        lines: [BoardPulseLine] = [],
    ) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(idleSince) / 60))
        return "Leerlauf-Alarm: \(repository) hat seit \(minutes) min \(waiting.count) offene(s) Ticket(s) und "
            + "keinen laufenden Worker; der Lead hat nach \(wakes) Weckrufe(n) nicht reagiert.\n"
            + list(waiting, lines: lines)
    }

    private static func list(_ waiting: [BoardItem], lines: [BoardPulseLine]) -> String {
        let entries: [String]
        if lines.isEmpty {
            entries = waiting.map { "- \($0.reference.text) (\($0.column.rawValue))" }
        } else {
            let acceptance = lines.filter { $0.column == .umgesetzt }.map(\.text)
            let other = lines.filter { $0.column != .umgesetzt }.map(\.text)
            let ordinaryLimit = wakeLineLimit - min(acceptanceWakeLineLimit, acceptance.count)
            entries = Array(other.prefix(ordinaryLimit)) + Array(acceptance.prefix(acceptanceWakeLineLimit))
        }
        let shown = entries.prefix(wakeLineLimit)
        let omitted = (lines.isEmpty ? waiting.count : lines.count) - shown.count
        let rest = omitted > 0 ? ["- … und \(omitted) weitere"] : []
        return (shown + rest).joined(separator: "\n")
    }
}

/// TC#196, part 3: an external order with `keep_acceptance` keeps acceptance and integration with its requester;
/// the project's lead still hears of its result, as information only. The text says so, and nothing marks the
/// lead as asked, so no acceptance duty of the lead follows from it.
public enum BoardKeptAcceptanceNotice {
    static let summaryLength = 600

    public static func text(
        delegationID: String, agent: String, outcome: String, summary: String, path: String?,
    ) -> String {
        let requester = agent.isEmpty ? "unbekannt" : agent
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let cut = trimmed.count > summaryLength ? String(trimmed.prefix(summaryLength)) + " …" : trimmed
        let place = path.map { "\nOrt: \($0)" } ?? ""
        return "[Cockpit] Nur zur Kenntnis, keine Abnahme durch dich: Externer Auftrag \(delegationID) von "
            + "\(requester) meldet „\(outcome)“.\(place)\n\(cut)\n\nAbnahme und Integration bleiben beim "
            + "Auftraggeber (keep_acceptance); du brauchst dafür kein cockpit_lead_decision. Berührt das Ergebnis "
            + "Tickets deines Projekts, berücksichtige es bei deiner Planung."
    }
}
