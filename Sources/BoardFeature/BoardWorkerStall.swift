import CoreDomain
import Foundation

/// TC#290: a ticket in "In Arbeit" whose worker the receipt still calls running (or that has no receipt) but that
/// cannot work, and a ticket whose work is already merged. Pure rules; the housekeeping slot reads the worker's
/// tile, its account's quota verdict and the merge proof, and writes through `BoardWorkflow.releaseLostWorker`
/// (rules 1 and 2, the TC#188/TC#223 release with comment and lead event) or the move to "Abnahme" (rule 3).
/// A successful report or a handover to the lead is never released here: evidence or the lead decides those, and
/// every other receipt state is already `BoardWorkerLoss`'s.
public enum BoardWorkerStall {
    /// Rule 1: how long a tile stays `limited` or `unavailable` before its exhausted worker gives the slot back.
    public static let stalledPeriod: TimeInterval = 30 * 60
    /// Rule 2: how old a binding grows before a gone or idle worker loses it.
    public static let abandonedPeriod: TimeInterval = 24 * 60 * 60

    /// What the cockpit sees of the bound worker's tile (the tile of `binding.sessionID`).
    public struct Tile: Equatable, Sendable {
        /// Since when the tile shows `limited` or `unavailable`; nil while it shows anything else.
        public var stalledSince: Date?
        /// The tile's last activity (`WorkspaceSession.lastActivityAt`, else its `updatedAt`).
        public var lastActivityAt: Date

        public init(stalledSince: Date? = nil, lastActivityAt: Date) {
            self.stalledSince = stalledSince
            self.lastActivityAt = lastActivityAt
        }
    }

    /// The bound worker as the housekeeping slot reads it.
    public struct Worker: Equatable, Sendable {
        /// The delegation receipt's word (`CockpitBoardHousekeeping.fact`).
        public var fact: BoardWorkerFact
        /// Nil: no session carries the binding's session ID, visible or running hidden, once the sessions
        /// are restored after a launch; the caller passes a tile for every session it knows.
        public var tile: Tile?
        /// The worker account's quota verdict is `.exhausted` until its reset; `.room` and `.unconfirmed` are
        /// not: the limit switch takes such a worker on.
        public var quotaExhausted: Bool

        public init(fact: BoardWorkerFact, tile: Tile?, quotaExhausted: Bool = false) {
            self.fact = fact
            self.tile = tile
            self.quotaExhausted = quotaExhausted
        }
    }

    /// Rules 1 and 2: why the worker no longer holds `item`, or nil while it does. The binding's age is the
    /// item's `updatedAt` (`BoardReadyEscalation.readySince`); without it rule 2 never fires.
    public static func releaseReason(_ item: BoardItem, worker: Worker, now: Date) -> String? {
        switch worker.fact {
        case .running, .missing: break
        case .reported, .forwarded, .declined, .ended: return nil
        }
        if let since = worker.tile?.stalledSince, now.timeIntervalSince(since) >= stalledPeriod,
           worker.quotaExhausted {
            return "Worker seit über \(Int(stalledPeriod / 60)) Minuten limitiert oder nicht verfügbar, "
                + "Kontingent seines Kontos bis zum Reset erschöpft"
        }
        guard let boundSince = BoardReadyEscalation.readySince(item),
              now.timeIntervalSince(boundSince) > abandonedPeriod else { return nil }
        let hours = Int(abandonedPeriod / 3600)
        guard let tile = worker.tile else {
            return "Bindung älter als \(hours) Stunden, die Worker-Session gibt es nicht mehr"
        }
        guard now.timeIntervalSince(tile.lastActivityAt) > abandonedPeriod else { return nil }
        return "Bindung älter als \(hours) Stunden, Worker seit über \(hours) Stunden ohne Aktivität"
    }

    /// Rule 3: a bound ticket in "In Arbeit" whose reported commit is on `origin/<default>` moves to "Abnahme",
    /// where it takes no slot (`BoardWIPLimits.counts`). It never fights the TC#216 derivation: a delivered
    /// ticket (label `umgesetzt`) and every other column stay as they stand, and a ticket the derivation already
    /// carries past "In Arbeit" (E2E on the current candidate) is left to the evidence slot. In "Abnahme" without
    /// E2E the derivation proves less, but the slot never writes such a reset (`CockpitBoardEvidenceSync`).
    /// A worker `BoardWorkerLoss` counts as lost (failure, stop, refusal, end) is never moved: its handback head
    /// may be the commit it started from, trivially merged, and the ticket belongs back in "Bereit".
    public static func movesToAcceptance(
        _ item: BoardItem, worker: BoardWorkerFact, evidence: BoardEvidence, now: Date,
    ) -> Bool {
        guard item.column == .inArbeit, item.binding != nil, !item.isDelivered, evidence.mergedToRemoteDefault,
              BoardWorkerLoss.reason(worker) == nil
        else { return false }
        return BoardStatusDerivation.derive(item: item, evidence: evidence, now: now).column == .inArbeit
    }

    public static func acceptanceComment(candidate: String?) -> String {
        "Status: „\(BoardColumn.inArbeit.rawValue)“ → „\(BoardColumn.abnahme.rawValue)“. Der gemeldete Commit"
            + (candidate.map { " (Kandidat \($0))" } ?? "")
            + " liegt schon auf dem Default-Branch des Remotes. Das Ticket belegt keinen WIP-Platz mehr "
            + "und wartet auf die Abnahme durch den Lead."
    }

    /// The event the ticket's lead gets (the orchestrator without a lead).
    public static func acceptanceLeadText(_ reference: BoardIssueReference, candidate: String?) -> String {
        "Board: \(reference.text) ist in „\(BoardColumn.abnahme.rawValue)“, sein Commit"
            + (candidate.map { " (\($0))" } ?? "")
            + " liegt schon auf dem Default-Branch. Bitte am Kandidaten abnehmen."
    }
}
