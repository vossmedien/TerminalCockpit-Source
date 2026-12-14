import BoardFeature
import CompanionFeature
import CoreDomain
import Foundation

enum CockpitBoardEvidenceSync {
    /// Ceiling: each item costs a handback listing read and up to nine Git calls (worker HEAD and reflog,
    /// default branch, merge and delivery ancestry), so a pass handles at most this many items; the cursor
    /// rotates through the rest on the next passes. Upgrade path: one
    /// shared handback listing per pass and per-project Git batching.
    static let itemsPerPass = 4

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

    static func isReadyForImplemented(_ evidence: BoardEvidence) -> Bool {
        evidence.hasE2EForCurrentCandidate && evidence.mergedToRemoteDefault && evidence.deliveredIn == nil
            && evidence.completesTicket
    }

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

    static func unboundStep(_ item: BoardItem, evidence: BoardEvidence, now: Date) -> BoardItem? {
        var judged = item
        judged.binding = BoardWorkBinding(delegationID: "", sessionID: "")
        guard var next = forwardStep(judged, evidence: evidence, now: now) else { return nil }
        next.binding = nil
        return next
    }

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
