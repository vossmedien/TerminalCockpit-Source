import AppKit
import TerminalAPI

extension CockpitTerminalView {
    func invalidatePastedDraftOwnership() {
        guard userInputProvenance.containsManualPaste else { return }
        userInputProvenance = .init(containsManualPaste: true, ownsWholeDraft: false)
    }

    /// Called only by the native Paste action. Automated sendPastedText deliberately bypasses it.
    func recordUserPaste(_ text: String, intoEmptyDraft: Bool) {
        guard !text.isEmpty else { return }
        lastUserKeyAt = Date()
        inputClearCheck?.cancel()
        if intoEmptyDraft {
            typedSinceSubmit = ""
            userInputProvenance = .init(containsManualPaste: true, ownsWholeDraft: true)
        } else {
            userInputProvenance = .init(
                containsManualPaste: true, ownsWholeDraft: userInputProvenance.ownsWholeDraft,
            )
        }
        typedSinceSubmit += text
    }
}
