import Foundation
@preconcurrency import SwiftTerm
import TerminalAPI

extension SwiftTermSession: TerminalDraftPasting {
    public var submitRestriction: (@MainActor (String) -> String?)? {
        get { terminalView.submitRestriction }
        set { terminalView.submitRestriction = newValue }
    }

    public func setDraftPasteFeedbackHandler(_ handler: (@MainActor (String?) -> Void)?) {
        terminalView.draftPasteFeedbackHandler = handler
    }

    public func pasteDraftUnderWorkRestriction(_ text: String) throws -> Bool {
        guard isRunning else { throw TerminalError.notRunning }
        return terminalView.pasteHeldDraft(text, manualPaste: false)
    }
}

public extension SwiftTermSession {
    func sendPastedText(_ text: String) throws {
        guard isRunning else { throw TerminalError.notRunning }
        // A pending clear re-check belongs to the input before this paste; it must not wipe the new text.
        terminalView.inputClearCheck?.cancel()
        terminalView.inputClearCheck = nil
        guard !terminalView.holds(.paste(text)) else { return }
        // The renderer is suspended for background tiles. Only the headless terminal has
        // consumed every mode change emitted by the live process (including paste mode).
        let bracketedPaste = terminalView.withStateTerminal(\.bracketedPasteMode)
        if bracketedPaste {
            try send(Data(EscapeSequences.bracketedPasteStart))
        }
        try send(Data(text.utf8))
        if bracketedPaste {
            try send(Data(EscapeSequences.bracketedPasteEnd))
        }
    }
}
