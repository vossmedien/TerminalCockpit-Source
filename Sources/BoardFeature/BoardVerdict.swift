import CoreDomain
import Foundation

/// The user's answer to an item in "Bitte prüfen" (§7.3); the composition hands it to the board.
public enum BoardUserVerdict: Equatable, Sendable {
    case fits
    case stillBroken
}

public enum BoardVerdictRefusal: Error, Equatable, Sendable {
    /// "Passt" applies only in "Bitte prüfen" (a done item keeps its column), "Noch kaputt" only there or
    /// after "Erledigt"/"Abgenommen".
    case notReviewable(BoardColumn)
    /// Binding, merge, delivery or stage proof is missing, or the derivation did not close the item.
    case proofMissing
}

/// Machine proofs for an item's current work (board plan §7.2), read by the caller from Git, delivery
/// receipts and the acceptance budget by the item's binding. Item fields alone are no proof: anyone can
/// edit the project fields or drag a card by hand.
public protocol BoardEvidenceCollecting: Sendable {
    func evidence(for item: BoardItem) async -> BoardEvidence
}

public extension BoardWorkflow {
    /// "Passt" (board plan §7.2/§7.3): the user's confirmation joins the collected machine proofs and
    /// `BoardStatusDerivation` decides the column; "Erledigt" is never set directly. Only after the
    /// derivation would close the item is the acceptance note commented (before the write, so a failed
    /// comment changes nothing and a retry writes both), so a refused attempt leaves no note and a repeated
    /// tap on a done item adds none.
    @discardableResult
    func confirm(
        _ reference: BoardIssueReference, evidence collector: any BoardEvidenceCollecting, now: Date = Date(),
    ) async throws -> BoardItem {
        let item = try await board.item(reference)
        if item.column.isDone {
            return item
        }
        guard item.column == .bittePruefen else { throw BoardVerdictRefusal.notReviewable(item.column) }
        var evidence = await collector.evidence(for: item)
        evidence.userConfirmed = true
        guard item.binding != nil, evidence.mergedToRemoteDefault, evidence.requiredStagesProven,
              let delivered = evidence.deliveredIn, let candidate = evidence.currentCandidate
        else { throw BoardVerdictRefusal.proofMissing }
        let closes = BoardStatusDerivation.updated(item, evidence: evidence, now: now, reviewPeriod: reviewPeriod)
            .item.column == .erledigt
        guard closes else { throw BoardVerdictRefusal.proofMissing }
        try await board.comment(
            on: reference, text: BoardVerdictComment.accepted(candidate: candidate, delivered: delivered),
        )
        let done = try await sync(reference, evidence: evidence, now: now)
        guard done.column == .erledigt else { throw BoardVerdictRefusal.proofMissing }
        return done
    }

    /// "Noch kaputt" from the user's verdict: only an item awaiting or past the user's check reopens; one
    /// already reopened and not started again takes the further note. An item still in work keeps its
    /// bound worker (a reopen would unbind it and invite a second start).
    /// The intake's duplicate path calls `reopen` directly.
    @discardableResult
    func stillBroken(
        _ reference: BoardIssueReference, note: String, localImages: [String] = [],
    ) async throws -> BoardItem {
        let item = try await board.item(reference)
        let alreadyReopened = item.isReopened && item.column == .briefing && item.binding == nil
        guard alreadyReopened || item.column == .bittePruefen || item.column.isDone else {
            throw BoardVerdictRefusal.notReviewable(item.column)
        }
        return try await reopen(reference, note: note, localImages: localImages)
    }
}

/// Comment texts of the user's verdict. They name build and candidate, never issue content.
public enum BoardVerdictComment {
    public static let acceptedHeading = "## Abgenommen"
    public static let stillBrokenHeading = "## Noch kaputt"

    public static func accepted(candidate: String, delivered: String) -> String {
        "\(acceptedHeading)\n\nNutzer hat in „Bitte prüfen“ bestätigt: Passt.\n"
            + "Kandidat: \(candidate)\nGeliefert in: \(delivered)"
    }

    /// `localImages` are file names only (no paths): the GitHub REST API has no image upload for
    /// comments, so a pasted picture stays in the cockpit's local folder.
    public static func stillBroken(note: String, localImages: [String], attachments: [String]) -> String {
        var parts = [stillBrokenHeading]
        // The note is the user's free text: a pasted token or password is masked like intake text (§7.3).
        let words = BoardSecretMasking.mask(note.trimmingCharacters(in: .whitespacesAndNewlines)).text
        if !words.isEmpty {
            parts.append(words)
        }
        parts += attachments.map { "![Anhang](\($0))" }
        parts += localImages.map { "Bild lokal: \($0)" }
        return parts.joined(separator: "\n\n")
    }
}
