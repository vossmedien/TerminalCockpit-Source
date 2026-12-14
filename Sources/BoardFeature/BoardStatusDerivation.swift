import CoreDomain
import Foundation

/// The column an item may hold given its evidence, and why it may not hold more.
public struct BoardDerivation: Equatable, Sendable {
    public var column: BoardColumn
    /// Every proof still missing on the way to `erledigt`, in board order.
    public var gaps: [BoardEvidenceGap]
    /// The claimed column when evidence did not carry it (manual move, outdated candidate).
    public var resetFrom: BoardColumn?
    /// `erledigt` because the review period ran out without user feedback.
    public var closedWithoutFeedback: Bool
    /// Required briefing sections missing or empty; set only when `Bereit` was claimed without them.
    public var missingBriefingSections: [String] = []

    /// The comment the board gets with this change; nil when nothing needs explaining.
    public var comment: String? {
        if let refusal = BoardBriefing.refusal(missing: missingBriefingSections) {
            return "Status zurückgesetzt: „\(BoardColumn.bereit.rawValue)“ → „\(column.rawValue)“. " + refusal
        }
        if let resetFrom {
            let missing = gaps.filter { $0.requiredFor <= BoardStatusDerivation.rank(resetFrom) }
            return "Status zurückgesetzt: „\(resetFrom.rawValue)“ → „\(column.rawValue)“. Fehlender Beleg:\n"
                + missing.map { "- " + $0.text }.joined(separator: "\n")
        }
        return closedWithoutFeedback ? "Erledigt ohne Nutzerrückmeldung: Prüffrist abgelaufen." : nil
    }
}

/// Pure status derivation (§7.2, §8.1 of the board plan): the cockpit-owned columns follow evidence,
/// `Abnahme` needs E2E evidence on the current candidate, `Erledigt` exists only with delivery proof.
public enum BoardStatusDerivation {
    /// Assumption until the user decides (board plan §16.2): seven days, adjustable per project.
    public static let defaultReviewPeriod: TimeInterval = 7 * 24 * 60 * 60

    /// Columns the cockpit sets from evidence, in order; each needs everything before it.
    static let evidenceColumns: [BoardColumn] = [.inArbeit, .abnahme, .bittePruefen, .erledigt]

    /// A claimed evidence column nothing proves falls back here, so the lead re-checks the briefing
    /// before anything starts again (assumption; the board keeps no earlier column).
    static let unprovenFallback: BoardColumn = .briefing

    static func rank(_ column: BoardColumn) -> Int {
        evidenceColumns.firstIndex(of: column) ?? -1
    }

    public static func derive(
        item: BoardItem, evidence: BoardEvidence, now: Date, reviewPeriod: TimeInterval = defaultReviewPeriod,
    ) -> BoardDerivation {
        let gaps = gaps(item: item, evidence: evidence, now: now, reviewPeriod: reviewPeriod)
        let provenRank = (gaps.map(\.requiredFor).min() ?? evidenceColumns.count) - 1
        let proven = provenRank >= 0 ? evidenceColumns[provenRank] : nil
        let target: BoardColumn = switch item.column {
        case .eingang, .zugeordnet, .briefing, .bereit: proven ?? item.column
        // A pending user decision holds the item until the work is proven done.
        case .wartetAufDich: proven == .erledigt ? .erledigt : .wartetAufDich
        case .inArbeit, .abnahme, .bittePruefen, .erledigt: proven ?? unprovenFallback
        // TC#216: an unknown option, and the new stages until their derivation ships, stay as they stand.
        case .umgesetzt, .abgenommen, .unbekannt: item.column
        }
        let claimedRank = rank(item.column)
        var derivation = BoardDerivation(
            column: target, gaps: gaps,
            resetFrom: claimedRank > rank(target) ? item.column : nil,
            closedWithoutFeedback: target == .erledigt && !evidence.userConfirmed,
        )
        // §6.1 / AC-2: `Bereit` needs a complete briefing; otherwise the lead re-checks it.
        let missing = BoardBriefing.missingSections(in: evidence.briefingBody)
        if item.column == .bereit, target == .bereit, !missing.isEmpty {
            derivation.column = .briefing
            derivation.missingBriefingSections = missing
        }
        return derivation
    }

    /// The item as the cockpit writes it: derived column plus the evidence fields it owns.
    public static func updated(
        _ item: BoardItem, evidence: BoardEvidence, now: Date, reviewPeriod: TimeInterval = defaultReviewPeriod,
    ) -> (item: BoardItem, derivation: BoardDerivation) {
        let derivation = derive(item: item, evidence: evidence, now: now, reviewPeriod: reviewPeriod)
        var result = item
        result.column = derivation.column
        result.candidate = evidence.currentCandidate ?? item.candidate
        result.deliveredIn = evidence.deliveredIn ?? item.deliveredIn
        result.reviewRound = min(max(0, evidence.correctionRounds), AcceptanceBudget.maximumCorrectionRounds)
        return (result, derivation)
    }

    private static func gaps(
        item: BoardItem, evidence: BoardEvidence, now: Date, reviewPeriod: TimeInterval,
    ) -> [BoardEvidenceGap] {
        let deadline = evidence.deliveredAt.map { $0.addingTimeInterval(reviewPeriod) }
        // The period closes only an item the user could see in "Bitte prüfen" (or one it already closed):
        // an old delivery must not take an item from "Abnahme" straight to "Erledigt" without feedback.
        let periodOver = [.bittePruefen, .erledigt].contains(item.column) && (deadline.map { now >= $0 } ?? false)
        let checks: [(Bool, BoardEvidenceGap)] = [
            (item.binding != nil, .noDelegationBound),
            (evidence.hasE2EForCurrentCandidate, .e2eMissing(candidate: evidence.currentCandidate)),
            (evidence.mergedToRemoteDefault, .notMergedToRemoteDefault),
            (evidence.deliveredIn != nil, .notInDeliveredArtifact),
            (evidence.requiredStagesProven, .requiredStagesMissing),
            (evidence.userConfirmed || periodOver, .awaitingUserConfirmation(until: deadline)),
        ]
        return checks.filter { !$0.0 }.map(\.1)
    }
}

extension BoardEvidenceGap {
    /// The rank of the first evidence column this proof is required for.
    var requiredFor: Int {
        switch self {
        case .noDelegationBound: BoardStatusDerivation.rank(.inArbeit)
        case .e2eMissing: BoardStatusDerivation.rank(.abnahme)
        case .notMergedToRemoteDefault, .notInDeliveredArtifact: BoardStatusDerivation.rank(.bittePruefen)
        case .requiredStagesMissing, .awaitingUserConfirmation: BoardStatusDerivation.rank(.erledigt)
        }
    }
}
