import AppKit
@preconcurrency import SwiftTerm
import TerminalAPI

extension CockpitTerminalView {
    /// Sends the checked clipboard snapshot, not a second read that could contain different bytes.
    @discardableResult
    func pasteHeldDraft(_ text: String, manualPaste: Bool = true) -> Bool {
        let bracketed = liveBracketedPaste
        guard workInputRestriction?() != nil, permitsHeldDraft(text, bracketedPaste: bracketed)
        else {
            let unavailable = !isRendererActive || isRendererReplayInProgress || isFeedingReplay
            draftPasteFeedbackHandler?(unavailable
                ? String(localized: "Einfügen wartet auf das aktive Terminal.", bundle: .main)
                : String(
                    localized: "Einfügen abgelehnt: Steuerzeichen oder unsichere Zeilenumbrüche.",
                    bundle: .main,
                ))
            NSSound.beep()
            return false
        }
        guard !text.isEmpty else { draftPasteFeedbackHandler?(nil); return true }
        if manualPaste {
            deleteMouseSelectionBeforePaste()
        }
        let empty = inputEditTarget(for: .clearInput)?.0.hasDraft == false
        let bytes = Array(text.utf8)
        // Use the same native paste framing as SwiftTerm, in one write. Never strip or rewrite
        // text to make it pass the hold; reject the entire unsafe paste before editing the draft.
        send(bracketed ? EscapeSequences.bracketedPasteStart + bytes + EscapeSequences
            .bracketedPasteEnd : bytes)
        if manualPaste {
            recordUserPaste(text, intoEmptyDraft: empty)
        }
        draftPasteFeedbackHandler?(nil)
        return true
    }

    private var liveBracketedPaste: Bool {
        isRendererActive && !isRendererReplayInProgress && !isFeedingReplay
            && withStateTerminal(\.bracketedPasteMode) && terminal.bracketedPasteMode
    }

    func permitsUserPaste(_ text: String) -> Bool {
        guard workInputRestriction?() != nil else { return true }
        return permitsHeldDraft(text, bracketedPaste: liveBracketedPaste)
    }

    private func permitsHeldDraft(_ text: String, bracketedPaste: Bool) -> Bool {
        guard isRendererActive, !isRendererReplayInProgress, !isFeedingReplay else { return false }
        // SwiftTerm's Paste uses the renderer's mode. Confirm it agrees with the live process
        // before allowing line breaks; raw CR/LF could submit work instead of editing a draft.
        return TerminalDraftPastePolicy.allows(text, bracketedPaste: bracketedPaste)
    }
}
