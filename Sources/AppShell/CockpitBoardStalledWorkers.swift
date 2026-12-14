import BoardFeature
import CoreDomain
import Foundation

/// TC#290: the housekeeping pass for tickets in "In Arbeit" that hold a WIP slot without a working worker. A
/// ticket whose reported commit is already on `origin/<default>` moves to "Abnahme" (rule 3, first: merged work
/// is never sent back to "Bereit"); otherwise a worker limited for 30 minutes on an exhausted account (rule 1) or
/// a binding older than a day whose worker is gone or idle (rule 2) goes back to "Bereit" through the TC#188
/// release (`BoardWorkflow.releaseLostWorker`, comment, lead event). The rules are `BoardWorkerStall`'s.
///
/// Not wired yet (TC#290 slice b): `runBoardHousekeeping` calls `run` with the slot's `items`, the unbound lead
/// starts, a cursor it keeps, the tile and quota reading per binding and `CockpitBoardEvidenceCollector`, and
/// hands each event to `reportBoardEvent`.
enum CockpitBoardStalledWorkers {
    /// One lead event: the ticket's repository and the text for its lead (the orchestrator without one).
    struct Event: Equatable, Sendable {
        var repository: String
        var text: String
    }

    struct Pass: Equatable, Sendable {
        var events: [Event] = []
        /// How many tickets the pass examined; the caller advances its cursor by it.
        var examined = 0
        /// Tickets sent back to "Bereit" (TC#421 hourly count).
        var released = 0
    }

    /// The tickets one pass examines: the housekeeping's release candidates (bound, in work, not delivered, not
    /// taken over by a lead's start), in a stable order, at most `itemsPerPass` from `cursor` on. Each costs an
    /// evidence read (Git calls), so the cursor rotates through the rest on the next slots.
    static func due(_ items: [BoardItem], starting: [BoardIssueReference], cursor: Int) -> [BoardItem] {
        let candidates = CockpitBoardHousekeeping.releaseCandidates(items, starting: starting)
            .sorted { $0.reference.text < $1.reference.text }
        guard !candidates.isEmpty else { return [] }
        let start = cursor % candidates.count
        let count = min(CockpitBoardHousekeeping.itemsPerPass, candidates.count)
        return (0 ..< count).map { candidates[(start + $0) % candidates.count] }
    }

    static func run(
        items: [BoardItem], starting: [BoardIssueReference], cursor: Int, board: any BoardPort, now: Date,
        worker: (BoardWorkBinding) async -> BoardWorkerStall.Worker,
        evidence: (BoardItem) async -> BoardEvidence,
    ) async -> Pass {
        let picked = due(items, starting: starting, cursor: cursor)
        var pass = Pass(examined: picked.count)
        let workflow = BoardWorkflow(board: board)
        for item in picked {
            guard let binding = item.binding else { continue }
            let proofs = await evidence(item)
            let bound = await worker(binding)
            if BoardWorkerStall.movesToAcceptance(item, worker: bound.fact, evidence: proofs, now: now) {
                if let event = await moveToAcceptance(item, candidate: proofs.currentCandidate, board: board) {
                    pass.events.append(event)
                }
                continue
            }
            guard let reason = BoardWorkerStall.releaseReason(item, worker: bound, now: now) else { continue }
            do {
                guard try await workflow.releaseLostWorker(item.reference, binding: binding, reason: reason) != nil
                else { continue }
            } catch {
                CockpitOrchestrationLog.logger
                    .error("board stall release failed: \(error.localizedDescription, privacy: .public)")
                continue
            }
            pass.released += 1
            let text = BoardWorkerLoss.leadText(item.reference, delegationID: binding.delegationID, reason: reason)
            pass.events.append(Event(repository: item.reference.repository, text: text))
        }
        return pass
    }

    /// Writes "Abnahme" against the listed revision, so a ticket moved since the listing is never overwritten;
    /// the move stands even when its comment fails (the lead still hears of it).
    private static func moveToAcceptance(
        _ item: BoardItem, candidate: String?, board: any BoardPort,
    ) async -> Event? {
        var next = item
        next.column = .abnahme
        do {
            _ = try await board.write(next, expectedRevision: item.revision)
        } catch BoardPortError.staleRevision {
            return nil // moved since the listing: the next pass judges the fresh column
        } catch {
            CockpitOrchestrationLog.logger
                .error("board merged move failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        try? await board.comment(on: item.reference, text: BoardWorkerStall.acceptanceComment(candidate: candidate))
        let text = BoardWorkerStall.acceptanceLeadText(item.reference, candidate: candidate)
        return Event(repository: item.reference.repository, text: text)
    }
}
