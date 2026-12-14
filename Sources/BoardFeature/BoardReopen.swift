import CoreDomain
import Foundation

/// The section a reopened issue needs before new work (board plan §7.4).
public enum BoardReopenCause {
    public static let heading = "## Ursache"
    /// German reason for the lead; names the missing section.
    public static let missingText = "Wiedereröffnet: Abschnitt „Ursache“ fehlt oder ist leer"

    /// True when the body has a "## Ursache" section with text before the next heading.
    public static func isFilled(in body: String) -> Bool {
        var inSection = false
        for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("## ") {
                inSection = trimmed == heading
            } else if inSection, !trimmed.isEmpty {
                return true
            }
        }
        return false
    }
}

public extension BoardWorkflow {
    /// "Noch kaputt": comments the note, then reopens the same issue (label, column `Briefing`, binding
    /// released for a new start). The GitHub issue is opened again and `umgesetzt` removed, so the next board
    /// pass keeps it in `Briefing` and a restart takes a WIP slot again (TC#280). Image attachments are carried
    /// over as links in the comment (user decision 7 Nov 2026, board plan §7.3). The review round stays with the
    /// delegation budget.
    /// Note first: a failed comment changes nothing and a retry writes both; a failed state write after it
    /// is retried with the same note again (a duplicate note, never a lost one). An issue that is already
    /// reopened still gets the new note. Repeats of one phone command are filtered by its command ledger.
    @discardableResult
    func reopen(
        _ reference: BoardIssueReference, note: String, attachments: [String] = [], localImages: [String] = [],
    ) async throws -> BoardItem {
        try await board.comment(
            on: reference,
            text: BoardVerdictComment.stillBroken(note: note, localImages: localImages, attachments: attachments),
        )
        return try await update(reference) { current in
            var next = current
            next.column = .briefing
            next.labels.insert(BoardLabel.reopened)
            next.labels = next.labels.filter { !BoardLabel.isDelivered($0) }
            next.binding = nil
            next.isClosed = false
            return next == current ? nil : next
        }
    }

    /// Start that also enforces the reopen rule: new work on a reopened issue needs a filled
    /// "## Ursache" section in `body`.
    func start(
        _ reference: BoardIssueReference, body: String, delegations: any BoardDelegationStarting,
    ) async throws -> BoardItem {
        let item = try await board.item(reference)
        if item.isReopened, !BoardReopenCause.isFilled(in: body) {
            throw BoardStartRefusal.causeMissing
        }
        return try await start(reference, delegations: delegations)
    }
}
