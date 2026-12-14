import CockpitInboxFeature
import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    /// TC#188: words still in the focused text row after Return get exactly one controlled second Return,
    /// instead of asking the user to press it; nil once the dialog took them.
    static func confirmReturn(
        _ text: String, choice: TerminalChoice, lifecycle: TerminalLifecycleController, bound: @MainActor () -> Bool,
    ) async -> String? {
        var returns = 1
        while true {
            if await (try? fieldTookWords(text, choice: choice) { lifecycle.liveScreenText }) ?? false {
                return nil
            }
            // A key of the user's or another page: never a second Return, and nothing reads as taken.
            guard bound() else { return freeTextUnconfirmedText }
            let screen = lifecycle.liveScreenText
            let holds = DialogPage.focusedRowHolds(text, choice: choice, on: screen)
            let step = InboxAnswerSubmit.next(
                fieldHoldsWords: holds, dialogOpen: ClaudeDialogGuard.isOpen(screen: screen), returnsSent: returns,
                looks: 0,
            )
            switch step {
            case .taken: return nil
            case .resubmit:
                guard (try? lifecycle.send(Data("\r".utf8))) != nil else { return freeTextUnconfirmedText }
                returns += 1
            default: return holds ? freeTextStrandedText : freeTextUnconfirmedText
            }
        }
    }
}
