import Foundation

/// What the release queue watch remembers per channel between passes; kept over restarts, so a restart neither
/// wakes the lead again for the same queue state nor repeats the alarm.
public struct ReleaseQueueWatchState: Codable, Equatable, Sendable {
    /// The waiting entries (`id@commit`) the lead was last woken for, and when.
    public var wokenQueue: [String]?
    public var wokenAt: Date?
    /// The waiting entries the alarm last fired for, and when.
    public var alarmedQueue: [String]?
    public var alarmedAt: Date?

    public init(
        wokenQueue: [String]? = nil, wokenAt: Date? = nil, alarmedQueue: [String]? = nil, alarmedAt: Date? = nil,
    ) {
        self.wokenQueue = wokenQueue
        self.wokenAt = wokenAt
        self.alarmedQueue = alarmedQueue
        self.alarmedAt = alarmedAt
    }
}

/// One pass of the watch: the state to keep, whether to wake the lead or raise the alarm, and what waits.
public struct ReleaseQueueWatchStep: Equatable, Sendable {
    public var state: ReleaseQueueWatchState
    public var wake: Bool
    public var alarm: Bool
    /// The accepted entries that wait without lease and open candidate, oldest first.
    public var waiting: [ReleaseQueueEntry]
    /// Since when the oldest of them waits: its enqueue, or the last lease or candidate activity after it.
    public var waitingSince: Date?

    public init(
        state: ReleaseQueueWatchState, wake: Bool, alarm: Bool, waiting: [ReleaseQueueEntry], waitingSince: Date?,
    ) {
        self.state = state
        self.wake = wake
        self.alarm = alarm
        self.waiting = waiting
        self.waitingSince = waitingSince
    }
}

/// TC#212: an accepted queue entry never waits unnoticed. While no lease is active and no candidate is open, an
/// entry that has waited `wakeAfter` wakes the project's lead to build and deliver the collective candidate, once
/// per queue state (the set of `id@commit`; a new or changed entry is a new state with its own wait). When the
/// lead does not take the lease within `alarmAfter` of the last wake, a visible alarm fires once for that state.
/// A lease, an open candidate or an empty queue ends the episode and resets the state.
public enum ReleaseQueueWatch {
    public static let wakeAfter: TimeInterval = 30 * 60
    public static let alarmAfter: TimeInterval = 60 * 60

    /// The accepted, queued entries that nobody delivers: empty under an active lease or an open candidate.
    public static func waiting(_ channel: ReleaseChannelState, now: Date) -> [ReleaseQueueEntry] {
        guard channel.activeLease(at: now) == nil, !channel.hasOpenCandidate else { return [] }
        return channel.queue.filter { $0.status == .queued && !$0.acceptedBy.isEmpty }
            .sorted { $0.enqueuedAt < $1.enqueuedAt }
    }

    /// The queue state: which entries wait at which commit.
    public static func queueState(_ waiting: [ReleaseQueueEntry]) -> [String] {
        Set(waiting.map { "\($0.id)@\($0.commit)" }).sorted()
    }

    /// The latest moment someone worked the channel: an expired lease's end, the last change of a finished
    /// candidate, or the last lease or candidate event still in the bounded history. An entry waits from its
    /// enqueue or from this moment, whichever is later.
    static func lastActivity(_ channel: ReleaseChannelState, now: Date) -> Date? {
        let expiry = channel.lease.map(\.expiresAt).flatMap { $0 <= now ? $0 : nil }
        let candidate = channel.candidate.map(\.updatedAt).flatMap { $0 <= now ? $0 : nil }
        let event = channel.history.last { $0.kind.hasPrefix("lease.") || $0.kind.hasPrefix("candidate.") }?.at
        return [expiry, candidate, event].compactMap(\.self).max()
    }

    static func waitingStart(_ entry: ReleaseQueueEntry, activity: Date?) -> Date {
        max(entry.enqueuedAt, activity ?? entry.enqueuedAt)
    }

    public static func step(
        _ state: ReleaseQueueWatchState, channel: ReleaseChannelState, now: Date,
        wakeAfter: TimeInterval = wakeAfter, alarmAfter: TimeInterval = alarmAfter,
    ) -> ReleaseQueueWatchStep {
        let waiting = waiting(channel, now: now)
        guard !waiting.isEmpty else {
            return ReleaseQueueWatchStep(
                state: ReleaseQueueWatchState(), wake: false, alarm: false, waiting: [], waitingSince: nil,
            )
        }
        let activity = lastActivity(channel, now: now)
        let since = waiting.map { waitingStart($0, activity: activity) }.min()
        let current = queueState(waiting)
        let woken = Set(state.wokenQueue ?? [])
        var next = state
        // Only an entry the lead was not yet woken for and that has waited long enough wakes again.
        let wake = waiting.contains { entry in
            !woken.contains("\(entry.id)@\(entry.commit)")
                && now.timeIntervalSince(waitingStart(entry, activity: activity)) >= wakeAfter
        }
        if wake {
            next.wokenQueue = current
            next.wokenAt = now
        }
        let known = Set(next.wokenQueue ?? []).intersection(current)
        let alarm = !wake && !known.isSubset(of: Set(state.alarmedQueue ?? []))
            && next.wokenAt.map { now.timeIntervalSince($0) >= alarmAfter } == true
        if alarm {
            // Only the entries the lead was woken for: a newer entry keeps its own alarm after its own wake.
            next.alarmedQueue = known.sorted()
            next.alarmedAt = now
        }
        return ReleaseQueueWatchStep(state: next, wake: wake, alarm: alarm, waiting: waiting, waitingSince: since)
    }

    /// The event the lead gets: project, entries and waiting time only, no evidence content.
    public static func wakeText(project: String, waiting: [ReleaseQueueEntry], now: Date) -> String {
        "[Cockpit] Release: \(project) hat \(waiting.count) abgenommene(n) Eintrag/Einträge in der Warteschlange, "
            + "ohne Lease und ohne offenen Kandidaten:\n" + list(waiting, now: now)
            + "\nBitte den Sammel-Kandidaten bauen und liefern (cockpit_release_lease, Kandidat bauen, "
            + "liefern; Skill cockpit-operations) oder den Grund für das Warten vermerken."
    }

    public static func alarmText(project: String, waiting: [ReleaseQueueEntry], since: Date, now: Date) -> String {
        "Release-Alarm: \(project) hat seit \(minutes(since, now)) min \(waiting.count) abgenommene(n) "
            + "Eintrag/Einträge ohne Lease und ohne Kandidaten; der Lead hat nach der Weckung nicht geliefert.\n"
            + list(waiting, now: now)
    }

    private static func minutes(_ since: Date, _ now: Date) -> Int {
        max(0, Int(now.timeIntervalSince(since) / 60))
    }

    private static func list(_ waiting: [ReleaseQueueEntry], now: Date) -> String {
        let shown = waiting.prefix(12).map {
            "- \($0.branch) @ \($0.commit.prefix(8)) (Eintrag \($0.id), abgenommen von \($0.acceptedBy), "
                + "seit \(minutes($0.enqueuedAt, now)) min)"
        }
        let rest = waiting.count > shown.count ? ["- … und \(waiting.count - shown.count) weitere"] : []
        return (shown + rest).joined(separator: "\n")
    }
}
