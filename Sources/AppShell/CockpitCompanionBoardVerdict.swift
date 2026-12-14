import BoardFeature
import CompanionAPI
import CoreDomain
import Foundation

extension CockpitRootView {
    /// The iPhone's "Passt" / "Noch kaputt" runs the same code as the Mac's buttons
    /// (`CockpitBoardComposition.submit`). The validator already checked shape, level and note.
    func boardVerdictFromCompanion(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard let verdict = command.boardVerdict, let parsed = verdict.parsed else { return .malformed }
        do { try await execution.requireForEffect() } catch { return .notPermitted }
        if let occurrence = verdict.occurrence,
           !CockpitBoardWaitingQuestions.ids(CockpitBoardOverviewSource.shared.entries).contains(occurrence) {
            explain(command.commandID, String(
                localized: "Das Issue steht inzwischen in einem anderen Stand. Prüfe die aktuelle Mitteilung.",
                bundle: .main,
            ))
            return .targetGone
        }
        let note = verdict.fits ? nil : BoardVerdictNote(text: command.text ?? "", imageJPEG: command.imageData)
        let done = await CockpitBoardComposition.shared.submit(
            verdict.fits ? .fits : .stillBroken, note: note,
            for: BoardIssueReference(repository: parsed.repository, number: parsed.number),
            commandID: command.commandID,
        )
        guard done else {
            explain(command.commandID, String(
                localized: "Das Board hat das Urteil nicht angenommen. Prüfe die Verbindung am Mac.", bundle: .main,
            ))
            return .failed
        }
        return nil
    }
}
