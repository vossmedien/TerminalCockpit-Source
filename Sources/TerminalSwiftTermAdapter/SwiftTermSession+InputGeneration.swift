public extension SwiftTermSession {
    var userInputGeneration: UInt64? {
        terminalView.manualInputGeneration
    }
}

extension CockpitTerminalView {
    /// Invalidate synchronously before any manual mutation can invoke a product callback.
    /// Never reset: process restarts and submit-interceptor changes must not revive old proof.
    func noteManualInputMutation() {
        guard let generation = manualInputGeneration else { return }
        let (next, overflow) = generation.addingReportingOverflow(1)
        manualInputGeneration = overflow ? nil : next
    }
}
