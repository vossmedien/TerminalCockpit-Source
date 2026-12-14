import CoreDomain
import Foundation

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

    static func idleReason(_ item: BoardItem, worker: IdleWorker, now: Date = Date()) -> String? {
        guard item.column == .inArbeit, !item.isDelivered, !worker.hasPendingLaunch else { return nil }
        let moved = BoardReadyEscalation.readySince(item)
        let since: Date?
        let reason: String
        switch (worker.fact, worker.tileOpen) {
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
