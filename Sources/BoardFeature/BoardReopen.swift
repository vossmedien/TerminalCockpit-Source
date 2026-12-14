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
