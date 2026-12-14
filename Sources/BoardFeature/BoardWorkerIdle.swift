import CoreDomain
import Foundation

/// TC#393/TC#421: a bound ticket in "In Arbeit" nobody works on returns to "Bereit" after `idleGrace` and goes to
/// its lead. On 11.12.2026 projectx #920 and ios-location-guru #74/#81/#82/#83 stood there for 6 to 12 hours: their
/// delegations had reported success and were accepted with a commit, the worker tiles were closed, and nothing
/// moved them (one commit was not merged, the other a part of its ticket, TC#364). `reason(_:verdict:tileOpen:…)`
/// keeps such a ticket for its evidence; meanwhile the lead could neither set "Bereit" (the Cockpit holds "In
/// Arbeit", `CockpitBoardStatusRequests.held`) nor start anew (already bound).
public extension BoardWorkerLoss {
    /// How long a bound ticket in "In Arbeit" stands without running work before it returns to "Bereit".
    static let idleGrace: TimeInterval = 30 * 60

    /// What the idle rule reads of the worker a ticket is bound to.
    struct IdleWorker: Equatable, Sendable {
        public var fact: BoardWorkerFact
        /// The lead's decision on a successful report, as `reason(_:verdict:tileOpen:orphaned:)` reads it.
        public var verdict: BoardLeadVerdict?
        public var tileOpen: Bool
        /// Since when the open tile rests under its own confirmed stop without a process; nil while it may run.
        public var stoppedSince: Date?
        public var receiptUpdatedAt: Date?
        /// A queued launch for the delegation takes the ticket over.
        public var hasPendingLaunch: Bool

        public init(
            fact: BoardWorkerFact, verdict: BoardLeadVerdict? = nil, tileOpen: Bool, stoppedSince: Date? = nil,
            receiptUpdatedAt: Date? = nil, hasPendingLaunch: Bool = false,
        ) {
            self.fact = fact
            self.verdict = verdict
            self.tileOpen = tileOpen
            self.stoppedSince = stoppedSince
            self.receiptUpdatedAt = receiptUpdatedAt
            self.hasPendingLaunch = hasPendingLaunch
        }
    }

    private static var idleMinutes: Int {
        Int(idleGrace / 60)
    }

    static var acceptedIdleReason: String {
        "Auftrag abgenommen, seit \(idleMinutes) Minuten ohne Folgeauftrag"
    }

    static var stoppedIdleReason: String {
        "Worker seit \(idleMinutes) Minuten gestoppt"
    }

    /// Why the ticket returns to "Bereit", or nil while it stays. Two cases, each only once the worker and the
    /// board item stood still for `idleGrace` (a hand move or a new binding starts the time anew):
    /// - an accepted delegation with commit whose tile is closed. The caller keeps the binding, so the next start
    ///   reads the decision as briefing (TC#41) and the ticket does not start by itself (TC#255);
    /// - a started worker whose open tile rests under its own stop (TC#393). The caller drops the binding; the
    ///   delegation itself stays the stopped worker's (TC#117).
    /// A report the lead has not decided keeps its ticket: the decision is the open step, and `BoardLeadWatch`
    /// wakes for it. An unknown age never expires.
    static func idleReason(_ item: BoardItem, worker: IdleWorker, now: Date = Date()) -> String? {
        guard item.column == .inArbeit, !item.isDelivered, !worker.hasPendingLaunch else { return nil }
        let moved = BoardReadyEscalation.readySince(item)
        let since: Date?
        let reason: String
        switch (worker.fact, worker.tileOpen) {
        // TC#388: an acceptance waiting for its E2E line keeps its ticket, marked, instead of a silent „Bereit“.
        case (.reported(.success, _), false) where worker.verdict == .accepted
            && !item.labels.contains(where: { BoardItem.blockReasonLabel($0) == BoardJourneyPending.value }):
            since = [worker.receiptUpdatedAt, moved].compactMap(\.self).max()
            reason = acceptedIdleReason
        case (.running, true):
            since = worker.stoppedSince.map { max($0, moved ?? $0) }
            reason = stoppedIdleReason
        default:
            return nil
        }
        guard let since, now.timeIntervalSince(since) >= idleGrace else { return nil }
        return reason
    }
}
