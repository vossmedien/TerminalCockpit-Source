import Foundation
import TerminalAPI

public extension TerminalLifecycleController {
    var processIdentifier: Int32? {
        session.processIdentifier
    }

    var existingProcessIdentity: TerminalProcessIdentity? {
        (session as? any TerminalProcessIdentityReading)?.existingProcessIdentity
    }

    var userInputGeneration: UInt64? {
        session.userInputGeneration
    }

    func setDraftPasteFeedbackHandler(_ handler: (@MainActor (String?) -> Void)?) {
        (session as? any TerminalDraftPasting)?.setDraftPasteFeedbackHandler(handler)
    }
}
