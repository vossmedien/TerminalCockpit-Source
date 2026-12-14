import CoreDomain
import Foundation

public extension BoardWorkerLoss {
    static let orphanedGrace: TimeInterval = 5 * 60
    static let missingReceiptOrphanGrace: TimeInterval = 10 * 60

    /// True when a bound ticket in "In Arbeit" has no open tile/launch and its receipt is missing or stale (TC#318).
    static func isOrphanedBinding(
        _ item: BoardItem, fact: BoardWorkerFact, receiptUpdatedAt: Date?,
        tileOpen: Bool, hasPendingLaunch: Bool = false, now: Date = Date(),
    ) -> Bool {
        guard !tileOpen, !hasPendingLaunch else { return false }
        switch fact {
        case .missing:
            return BoardReadyEscalation.readySince(item).map { now.timeIntervalSince($0) >= missingReceiptOrphanGrace }
                ?? true
        case .running:
            let stamp = receiptUpdatedAt ?? BoardReadyEscalation.readySince(item)
            return stamp.map { now.timeIntervalSince($0) >= orphanedGrace } ?? false
        default:
            return false
        }
    }

    /// Unbound tickets in "In Arbeit" without an active reservation, in-flight start, or accepted verdict (TC#318).
    static func unboundInProgressCandidates(
        _ items: [BoardItem], starting: [BoardIssueReference], inFlight: Set<BoardIssueReference>,
        decidedTickets: Set<Int> = [], now: Date = Date(),
    ) -> [BoardItem] {
        items.filter { item in
            item.column == .inArbeit && item.binding == nil && !item.isDelivered
                && !decidedTickets.contains(item.reference.number)
                && !starting.contains { BoardLeadReservations.same($0, item.reference) }
                && !inFlight.contains { BoardLeadReservations.same($0, item.reference) }
                && (BoardReadyEscalation.readySince(item).map { now.timeIntervalSince($0) >= orphanedGrace } ?? true)
        }
    }

    static func unboundComment() -> String {
        "Status zurückgesetzt: „\(BoardColumn.inArbeit.rawValue)“ → „\(BoardColumn.bereit.rawValue)“. "
            + "Das Ticket hat keine gebundene Worker-Session. Es wartet auf einen neuen Start durch den Lead."
    }
}

public extension BoardWorkflow {
    /// Returns an unbound ticket stuck in "In Arbeit" to "Bereit" with a comment (TC#318).
    @discardableResult
    func releaseUnboundInProgress(_ reference: BoardIssueReference) async throws -> BoardItem? {
        var released = false
        let written = try await update(reference) { current in
            released = false
            guard current.column == .inArbeit, current.binding == nil, !current.isDelivered else { return nil }
            released = true
            var ready = current
            ready.column = .bereit
            return ready
        }
        guard released else { return nil }
        try? await board.comment(on: reference, text: BoardWorkerLoss.unboundComment())
        return written
    }
}
