public extension TerminalLifecycleController {
    func setSubmitRestriction(_ restriction: (@MainActor (String) -> String?)?) {
        session.submitRestriction = restriction
    }

    /// Work restrictions hold submission, not editing the running terminal's draft.
    var allowsInputEdits: Bool {
        state.isInteractive
    }
}
