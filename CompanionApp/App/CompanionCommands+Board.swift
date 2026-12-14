import CompanionAPI
import Foundation
import UIKit

extension CompanionCommands {
    /// "Passt" / "Noch kaputt" on a board item that waits in "Bitte prüfen". The ID follows the
    /// waiting occurrence, the verdict and the words (`CompanionBoardVerdict.commandID`), so the same
    /// answer from the card, the sheet or a notification action reaches the Mac once.
    @discardableResult
    func sendBoardVerdict(
        issue: String, occurrence: String, project: String?, askedAt: Date?, fits: Bool, text: String?,
    ) async -> UUID? {
        let words = fits ? nil : text?.trimmingCharacters(in: .whitespacesAndNewlines)
        var command = CompanionCommand(
            commandID: CompanionBoardVerdict.commandID(occurrence: occurrence, issue: issue, fits: fits, text: words),
            action: .boardVerdict, text: words, deviceName: UIDevice.current.name,
        )
        command.boardVerdict = CompanionBoardVerdict(issue: issue, fits: fits, occurrence: occurrence)
        return await send(
            command, label: CompanionCommand.Action.boardVerdict.deliveryLabel(target: project),
            questionAskedAt: askedAt,
        )
    }

    @discardableResult
    func sendBoardVerdict(question: CompanionQuestion, fits: Bool, text: String?) async -> UUID? {
        guard let issue = question.boardIssue else { return nil }
        return await sendBoardVerdict(
            issue: issue, occurrence: question.questionID, project: question.project, askedAt: question.askedAt,
            fits: fits, text: text,
        )
    }
}
