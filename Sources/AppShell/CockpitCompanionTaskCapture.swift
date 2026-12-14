import BoardFeature
import CompanionAPI
import CoreDomain
import Foundation

extension CockpitRootView {
    /// Board commands from the iPhone: a captured task or a verdict on a delivered issue.
    func executeBoardCommand(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        command.action == .captureTask
            ? await captureTaskFromCompanion(command, execution: execution)
            : await boardVerdictFromCompanion(command, execution: execution)
    }

    /// `captureTask` from the iPhone (board plan §5.1): the same intake path as the Mac sheet. The
    /// command ledger admits each command once, so a retry cannot create a second issue; the answer to
    /// the phone names the issue, never its text.
    func captureTaskFromCompanion(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard execution.isCurrent else { return .notPermitted }
        let result = await CockpitBoardIntake.shared.capture(
            text: command.text ?? "", repository: command.captureRepository, source: .companion,
        )
        explain(command.commandID, CockpitBoardIntakeTexts.message(for: result))
        switch result {
        case .created, .commented, .reopened, .createdNotOnBoard: return nil
        case .notConnected: return .targetGone
        case let .refused(refusal):
            if case .repositoryNotAllowed = refusal {
                return .notPermitted
            }
            return .malformed
        case .failed: return .failed
        }
    }
}

/// The user-facing sentence for a capture result, on the Mac and as the answer to the phone.
enum CockpitBoardIntakeTexts {
    static func message(for result: CockpitBoardIntakeResult) -> String {
        switch result {
        case let .created(reference, masked):
            let base = String(localized: "Aufgabe erfasst: \(reference.text).", bundle: .main)
            return masked ? base + " " + String(
                localized: "Geheimnisse im Text wurden im Issue maskiert.", bundle: .main,
            ) : base
        case let .commented(reference):
            return String(localized: "Schon bekannt: als Kommentar an \(reference.text) ergänzt.", bundle: .main)
        case let .reopened(reference):
            return String(localized: "Schon erledigt gemeldet: \(reference.text) wurde wieder geöffnet.", bundle: .main)
        case let .createdNotOnBoard(number):
            return String(
                // swiftlint:disable:next line_length
                localized: "Issue #\(number) ist angelegt, konnte aber nicht ins Board eingehängt werden. Bitte nicht erneut erfassen.",
                bundle: .main,
            )
        case .notConnected:
            return String(localized: "Auf dem Mac ist kein Board angebunden.", bundle: .main)
        case .refused(.emptyText):
            return String(localized: "Bitte schreibe zuerst, was erledigt werden soll.", bundle: .main)
        case .refused(.textTooLong):
            return String(localized: "Der Text ist zu lang (höchstens 4000 Zeichen).", bundle: .main)
        case .refused(.repositoryNotAllowed):
            return String(localized: "Dieses Projekt ist für das Board nicht freigegeben.", bundle: .main)
        case .failed:
            return String(
                localized: "Das Board hat die Aufgabe nicht angenommen. Bitte später erneut versuchen.",
                bundle: .main,
            )
        }
    }
}
