import Foundation

/// When a leased upkeep slot of the question loop is due (TC#81, analysis §4.6). Pure value logic; the loop
/// supplies the held leases, the inbox revision and the time.
///
/// - Demand: the slot keeps its cadence while one of its leases is held (or, with `wakesOnInbox`, after an
///   inbox change); without demand it runs only on the 60 s safety net.
/// - Adaptive pause: after a run the slot rests at least `pauseFactor` times that run's duration (T3), at
///   most the safety net, so a slow read lengthens its own pause instead of occupying the main thread.
/// - Order: `ordered` lists due slots by their measured cost, the most expensive first.
/// - A slot whose run has not finished stays due: `CockpitQuestionLoop.runDetached` then logs its stall or
///   abandons the hung run, as before.
struct CockpitSlotPolicy {
    static let safetyNet: TimeInterval = 60
    static let pauseFactor: Double = 4
    /// The loop checks every 5 s; a 15 s slot must not slip to 20 s because a tick came a moment early.
    static let tolerance: TimeInterval = 1

    struct Demand: Equatable, Sendable {
        var leases: Set<CockpitLoopLease>
        var wakesOnInbox = false
    }

    private struct Entry {
        var startedAt: Date
        var inbox: Int
        var finishedAt: Date?
        var lastDuration: TimeInterval = 0
    }

    private var entries: [String: Entry] = [:]
    /// The last finished run's duration per slot, kept across runs for the order.
    private var costs: [String: TimeInterval] = [:]

    func isDue(
        _ name: String, cadence: TimeInterval, demand: Demand, held: Set<CockpitLoopLease>, inbox: Int = 0,
        now: Date,
    ) -> Bool {
        guard let entry = entries[name], now >= entry.startedAt else { return true }
        guard let finishedAt = entry.finishedAt else { return true }
        guard now >= finishedAt.addingTimeInterval(Self.pause(after: entry.lastDuration)) else { return false }
        let elapsed = now.timeIntervalSince(entry.startedAt)
        if elapsed >= Self.safetyNet - Self.tolerance {
            return true
        }
        let demanded = !demand.leases.isDisjoint(with: held) || (demand.wakesOnInbox && inbox != entry.inbox)
        return demanded && elapsed >= cadence - Self.tolerance
    }

    /// The rest after a run of `duration`: at least four times as long, at most the safety net.
    static func pause(after duration: TimeInterval) -> TimeInterval {
        min(max(duration, 0) * pauseFactor, safetyNet)
    }

    /// Records an admitted run at the inbox revision it will read.
    mutating func started(_ name: String, inbox: Int = 0, now: Date) {
        entries[name] = Entry(startedAt: now, inbox: inbox)
    }

    /// Records the end of a run; a name without a recorded start (an unleased slot) is ignored.
    mutating func finished(_ name: String, duration: TimeInterval, now: Date) {
        guard entries[name] != nil, entries[name]?.finishedAt == nil else { return }
        entries[name]?.finishedAt = now
        entries[name]?.lastDuration = duration
        costs[name] = duration
    }

    func cost(_ name: String) -> TimeInterval {
        costs[name] ?? 0
    }

    /// The most expensive slot first, so its off-main read starts before the cheap ones queue behind it;
    /// equal costs keep the caller's order.
    func ordered(_ names: [String]) -> [String] {
        names.enumerated().sorted { lhs, rhs in
            let left = cost(lhs.element)
            let right = cost(rhs.element)
            return left == right ? lhs.offset < rhs.offset : left > right
        }.map(\.element)
    }
}
