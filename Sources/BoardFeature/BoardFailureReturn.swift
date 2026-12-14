import CoreDomain
import Foundation

/// Where a failure came from (AC-O2): a failed local check or a reviewer's "nicht bestanden".
public enum BoardFailureSource: String, Equatable, Sendable {
    case localCheck
    case reviewer
}

/// One failure with its proof. `eventID` names the proof (check run or review verdict on a candidate),
/// so the same proof reported twice is one event. `evidenceRef` points at the proof, never at issue text.
public struct BoardFailureEvent: Equatable, Sendable {
    public var eventID: String
    public var source: BoardFailureSource
    public var reference: BoardIssueReference
    public var evidenceRef: String
    /// Short and factual (failed command or finding); the full proof stays behind `evidenceRef`.
    public var summary: String

    public init(
        eventID: String, source: BoardFailureSource, reference: BoardIssueReference,
        evidenceRef: String, summary: String,
    ) {
        self.eventID = eventID
        self.source = source
        self.reference = reference
        self.evidenceRef = evidenceRef
        self.summary = summary
    }
}

public enum BoardFailureAction: Equatable, Sendable {
    /// Back to the bound worker with the proof; `round` is the new correction round (old + 1).
    case returnToWorker(binding: BoardWorkBinding, round: Int, message: String)
    /// Two rounds are spent: lead or stronger model; the issue waits in "Wartet auf dich".
    case escalate(comment: String)
    /// This proof was handled before; nothing happens twice.
    case duplicate
    /// No worker is bound, so there is nobody to return to.
    case unbound
}

/// Pure rule of AC-O2. The round count is the delegation's acceptance budget (board plan §7.5,
/// ADR 0048) via `BoardReviewRounds`; this type keeps no count of its own.
public enum BoardFailureReturn {
    public static func decide(
        event: BoardFailureEvent, item: BoardItem, correctionRounds: Int, handled: Bool,
        complexity: BoardComplexity? = nil,
    ) -> BoardFailureAction {
        guard !handled else { return .duplicate }
        switch BoardReviewRounds.decide(correctionRounds: correctionRounds, complexity: complexity) {
        case .anotherRound:
            guard let binding = item.binding else { return .unbound }
            let round = max(0, correctionRounds) + 1
            return .returnToWorker(binding: binding, round: round, message: message(event, round: round))
        case let .escalate(raised):
            let reason = BoardReviewDecision.escalate(complexity: raised).comment ?? ""
            // The proof reference comes from worker or lead assessments: free text, masked for the issue (AC-14).
            return .escalate(comment: reason + " Beleg: " + BoardSecretMasking.mask(event.evidenceRef).text)
        }
    }

    /// German worker text: what failed, where the proof is, which round this is.
    public static func message(_ event: BoardFailureEvent, round: Int) -> String {
        let what = event.source == .localCheck
            ? "Ein lokaler Check ist fehlgeschlagen" : "Der Prüfer hat nicht bestanden"
        let maximum = AcceptanceBudget.maximumCorrectionRounds
        return "\(what) (Korrekturrunde \(round)/\(maximum)). \(event.summary)\n"
            + "Beleg: \(event.evidenceRef)\n"
            + "Bitte beheben, genau einen neuen Kandidaten bauen und erneut melden."
    }
}

/// What the app provides: the acceptance budget, the durable event ledger and delivery to the session.
public protocol BoardFailureHandling: Sendable {
    func correctionRounds(delegationID: String) async -> Int
    /// Sets the budget to `round` (absolute, so a repeat is harmless).
    func recordRound(delegationID: String, round: Int) async
    /// The round this proof was given when it was first returned, if it was.
    func claimedRound(eventID: String) async -> Int?
    func claim(eventID: String, round: Int) async
    func isComplete(eventID: String) async -> Bool
    func complete(eventID: String) async
    /// Idempotent per `eventID`; false when the session could not take it now.
    func deliver(to binding: BoardWorkBinding, eventID: String, text: String) async -> Bool
}

public extension BoardWorkflow {
    /// The lead's own `changesRequested` already returned the work and counted the round in the delegation's
    /// acceptance budget; only the board's `Prüfrunde` follows, with no message and no second count.
    @discardableResult
    func mirrorLeadRound(_ reference: BoardIssueReference, rounds: Int) async throws -> BoardItem {
        try await update(reference) { current in
            var next = current
            next.reviewRound = max(current.reviewRound, min(max(0, rounds), AcceptanceBudget.maximumCorrectionRounds))
            return next == current ? nil : next
        }
    }
}

public enum BoardFailureOutcome: Equatable, Sendable {
    case returned(round: Int)
    case escalated
    case duplicate
    case unbound
    /// Not delivered yet; reporting the same event again keeps its round.
    case deliveryPending
}

public struct BoardFailureService: Sendable {
    private let board: any BoardPort
    private let handling: any BoardFailureHandling

    public init(board: any BoardPort, handling: any BoardFailureHandling) {
        self.board = board
        self.handling = handling
    }

    public func report(
        _ event: BoardFailureEvent, complexity: BoardComplexity? = nil,
    ) async throws -> BoardFailureOutcome {
        let item = try await board.item(event.reference)
        let complete = await handling.isComplete(eventID: event.eventID)
        // A retry of an already returned proof keeps its round, so it never counts twice.
        let prior = await handling.claimedRound(eventID: event.eventID)
        var used = item.reviewRound
        if let delegation = item.binding?.delegationID {
            used = await max(used, handling.correctionRounds(delegationID: delegation))
        }
        if let prior {
            used = prior - 1
        }
        let workflow = BoardWorkflow(board: board)
        switch BoardFailureReturn.decide(
            event: event, item: item, correctionRounds: used, handled: complete, complexity: complexity,
        ) {
        case .duplicate:
            return .duplicate
        case .unbound:
            return .unbound
        case let .returnToWorker(binding, round, message):
            return try await returnToWorker(
                event, binding: binding, round: round, message: message, claimed: prior != nil,
            )
        case let .escalate(comment):
            let moved = try await workflow.update(event.reference) { current in
                var next = current
                next.column = .wartetAufDich
                return next == current ? nil : next
            }
            if item.column != moved.column {
                try await board.comment(on: event.reference, text: comment)
            }
            await handling.complete(eventID: event.eventID)
            return .escalated
        }
    }

    private func returnToWorker(
        _ event: BoardFailureEvent, binding: BoardWorkBinding, round: Int, message: String, claimed: Bool,
    ) async throws -> BoardFailureOutcome {
        if !claimed {
            await handling.claim(eventID: event.eventID, round: round)
        }
        guard await handling.deliver(to: binding, eventID: event.eventID, text: message) else {
            return .deliveryPending
        }
        await handling.recordRound(delegationID: binding.delegationID, round: round)
        _ = try await BoardWorkflow(board: board).update(event.reference) { current in
            var next = current
            next.reviewRound = max(current.reviewRound, round)
            return next == current ? nil : next
        }
        await handling.complete(eventID: event.eventID)
        return .returned(round: round)
    }
}
