import BoardFeature
import CompanionFeature
import CoreDomain
import Foundation

/// The 60 s board slot's machine step (board plan §7.2): a bound item in "In Arbeit" or "Abnahme" whose
/// collected proofs reach "Bitte prüfen" is moved there by `BoardWorkflow.sync`, which writes only a real
/// change; an item in "Bitte prüfen" is closed there once its review period ran out (AC-6). Short of that, a pure
/// forward step (TC#203) moves an item whose proofs carry it past its listed column, e.g. "In Arbeit" → "Abnahme"
/// once E2E on the current candidate is in; it writes against the listed revision, so a column moved since the
/// listing is never overwritten. The slot never resets a column on a partial read
/// (a reset with comment stays the job of the explicit verdict and the start paths).
/// TC#364: proven and merged work in "In Arbeit"/"Abnahme" moves on only when it declares the ticket done
/// (`BoardTicketCompletion.step`); a part leaves one progress comment per candidate and stays, and a candidate a hand
/// reset took back out of "Umgesetzt" (`BoardImplementedLedger`) is never moved again.
/// TC#388: a lead's `accepted` without an E2E line marks the ticket `grund:journey-ausstehend` (`BoardJourneyPending`)
/// until the proof is in.
enum CockpitBoardEvidenceSync {
    /// Ceiling: each item costs a handback listing read and up to nine Git calls (worker HEAD and reflog,
    /// default branch, merge and delivery ancestry), so a pass handles at most this many items; the cursor
    /// rotates through the rest on the next passes. Upgrade path: one
    /// shared handback listing per pass and per-project Git batching.
    static let itemsPerPass = 4

    /// The bound items in the evidence columns, and (TC#258) an unbound one in "In Arbeit" or "Abnahme" whose
    /// issue has a lead's standing ticket verdict (`CockpitBoardLeadDecisions.decidedTickets`).
    static func due(
        _ items: [BoardItem], cursor: Int, limit: Int = itemsPerPass, decidedTickets: Set<Int> = [],
    ) -> [BoardItem] {
        let bound = items.filter {
            $0.binding == nil
                ? decidedTickets.contains($0.reference.number) && unboundColumns.contains($0.column)
                : [.inArbeit, .abnahme, .bittePruefen].contains($0.column)
        }.sorted { $0.reference.text < $1.reference.text }
        guard !bound.isEmpty else { return [] }
        let start = cursor % bound.count
        return (0 ..< min(limit, bound.count)).map { bound[(start + $0) % bound.count] }
    }

    /// Everything "Bitte prüfen" needs besides the binding (`BoardStatusDerivation`).
    static func isComplete(_ evidence: BoardEvidence) -> Bool {
        evidence.hasE2EForCurrentCandidate && evidence.mergedToRemoteDefault && evidence.deliveredIn != nil
    }

    /// Accepted + E2E-proven + merged on `origin/<default>` without a delivered build yet -> moves to `Umgesetzt`
    /// (TC#318), once the work declares the ticket done (TC#364).
    static func isReadyForImplemented(_ evidence: BoardEvidence) -> Bool {
        evidence.hasE2EForCurrentCandidate && evidence.mergedToRemoteDefault && evidence.deliveredIn == nil
            && evidence.completesTicket
    }

    /// The item with its derived column when that column lies after the listed one without any reset;
    /// nil when the proofs hold it where it is or would take it back (TC#203).
    static func forwardStep(_ item: BoardItem, evidence: BoardEvidence, now: Date) -> BoardItem? {
        let (next, derivation) = BoardStatusDerivation.updated(item, evidence: evidence, now: now)
        guard derivation.resetFrom == nil, derivation.comment == nil,
              let from = forwardOrder.firstIndex(of: item.column),
              let to = forwardOrder.firstIndex(of: next.column), to > from
        else { return nil }
        return next
    }

    /// The evidence columns the slot visits, in board order.
    private static let forwardOrder: [BoardColumn] = [.inArbeit, .abnahme, .bittePruefen]

    /// The columns an unbound item with a ticket verdict leaves: it goes forward to "Bitte prüfen" and no further.
    private static let unboundColumns: Set<BoardColumn> = [.inArbeit, .abnahme]

    /// TC#258: an unbound item's forward step. The derivation demands a binding for every evidence column, so it is
    /// judged as if bound and written back without one; only a forward step without reset or comment is taken,
    /// never one past "Bitte prüfen". Ceiling: from there the user's "Noch kaputt" or closing the issue takes it on;
    /// "Passt" and the review period need a binding (`BoardWorkflow.confirm`, outside this slot).
    static func unboundStep(_ item: BoardItem, evidence: BoardEvidence, now: Date) -> BoardItem? {
        var judged = item
        judged.binding = BoardWorkBinding(delegationID: "", sessionID: "")
        guard var next = forwardStep(judged, evidence: evidence, now: now) else { return nil }
        next.binding = nil
        return next
    }

    /// The columns of an item back in work (a "Noch kaputt" reset, a hand move): its review period start is
    /// dropped, so the next delivery starts a new one (TC#257).
    static let workColumns: Set<BoardColumn> = [.eingang, .zugeordnet, .briefing, .bereit, .inArbeit, .abnahme]

    /// Returns how many items were examined, so the caller can advance its cursor.
    @discardableResult
    static func run(
        items: [BoardItem], cursor: Int, board: any BoardPort, collector: any BoardEvidenceCollecting,
        clock: CockpitBoardReviewClock = .shared, now: Date = Date(), decidedTickets: Set<Int> = [],
        book: CockpitBoardImplementedBook = .shared,
        onEvidence: @Sendable (BoardIssueReference, String, BoardEvidence) async -> Void = { _, _, _ in },
    ) async -> Int {
        clock.forget(items.filter { workColumns.contains($0.column) }.map(\.reference))
        book.update { $0.observe(items) }
        let picked = due(items, cursor: cursor, decidedTickets: decidedTickets)
        let workflow = BoardWorkflow(board: board)
        for item in picked {
            let evidence = await collector.evidence(for: item)
            await onEvidence(item.reference, item.revision, evidence)
            // An unbound item never takes the bound sync, whose derivation would reset it for the missing binding.
            let complete = item.binding != nil && isComplete(evidence)
            do {
                if let change = BoardJourneyPending.change(for: item, evidence: evidence) {
                    try await workflow.markJourneyPending(item, change) // TC#388; the next pass moves it on
                    continue
                }
                if BoardTicketCompletion.isProvenPart(item, evidence: evidence),
                   try await settleProvenWork(item, evidence: evidence, board: board, book: book) {
                    continue
                }
                if item.binding == nil {
                    if let next = unboundStep(item, evidence: evidence, now: now) {
                        _ = try await board.write(next, expectedRevision: item.revision)
                    }
                } else if complete {
                    try await workflow.sync(item.reference, evidence: evidence, now: now)
                } else if let next = forwardStep(item, evidence: evidence, now: now) {
                    _ = try await board.write(next, expectedRevision: item.revision)
                }
            } catch BoardPortError.staleRevision where !complete {
                continue // moved since the listing: the next pass judges the fresh column
            } catch {
                CockpitOrchestrationLog.logger
                    .error("board sync failed: \(String(describing: error), privacy: .public)")
            }
        }
        return picked.count
    }

    /// TC#364: proven, merged work in "In Arbeit"/"Abnahme". True when it was settled here (moved to "Umgesetzt",
    /// commented as a part, or held); false lets a declared, delivered completion take the paths after it.
    private static func settleProvenWork(
        _ item: BoardItem, evidence: BoardEvidence, board: any BoardPort, book: CockpitBoardImplementedBook,
    ) async throws -> Bool {
        let candidate = evidence.currentCandidate ?? ""
        let ledger = book.update { $0.holdIfPending(item.reference, candidate: candidate) }
        switch BoardTicketCompletion.step(for: item, evidence: evidence, ledger: ledger) {
        case .hold:
            return true
        case .noteProgress:
            try await board.comment(
                on: item.reference, text: BoardTicketCompletion.progressComment(candidate: evidence.currentCandidate),
            )
            book.update { $0.noteProgress(item.reference, candidate: candidate) }
            return true
        case .implement:
            guard isReadyForImplemented(evidence) else { return false }
            let workflow = BoardWorkflow(board: board)
            if let written = try await workflow.markImplemented(item, candidate: evidence.currentCandidate) {
                book.update { $0.recordImplemented(written) }
            }
            return true
        }
    }
}

extension CockpitBoardComposition {
    nonisolated static func entries(
        _ items: [BoardItem], collected: [BoardOverviewEntry] = [],
    ) -> [BoardOverviewEntry] {
        var previous: [BoardIssueReference: BoardOverviewEntry] = [:]
        for entry in collected where previous[entry.item.reference] == nil {
            previous[entry.item.reference] = entry
        }
        return items.map { item in
            if let prior = previous[item.reference], prior.item.revision == item.revision,
               prior.item.candidate == item.candidate,
               let evidence = prior.evidence {
                return BoardOverviewEntry(item: item, evidence: evidence)
            }
            let known = item.candidate != nil || item.deliveredIn != nil
            let evidence = known ? BoardEvidence(currentCandidate: item.candidate, deliveredIn: item.deliveredIn) : nil
            return BoardOverviewEntry(item: item, evidence: evidence)
        }
    }

    /// The user's verdict on a "Bitte prüfen" item keeps its local picture only after the comment succeeds.
    nonisolated static func apply(
        _ verdict: BoardUserVerdict, note: BoardVerdictNote?, for reference: BoardIssueReference,
        board: any BoardPort, images: CompanionImageInbox, commandID: UUID = UUID(),
        evidence: any BoardEvidenceCollecting = CockpitBoardEvidenceCollector(),
    ) async throws {
        let workflow = BoardWorkflow(board: board)
        switch verdict {
        case .fits:
            try await workflow.confirm(reference, evidence: evidence)
        case .stillBroken:
            var files: [URL] = []
            if let jpeg = note?.imageJPEG {
                try files.append(images.store(jpeg, commandID: commandID))
            }
            do {
                try await workflow.stillBroken(
                    reference, note: note?.text ?? "", localImages: files.map(\.lastPathComponent),
                )
            } catch {
                discardUnsubmittedImages(files)
                throw error
            }
        }
    }
}
