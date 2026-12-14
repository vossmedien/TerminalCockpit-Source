import Foundation

extension CockpitRootView {
    /// The existing app registry keeps startup and the native consumers alive without a visible window.
    func prepareAppOwnedWindow() async {
        // The OpenCode login state is read first, in every window and whatever the restore does,
        // before the journal recovery and the scheduler may choose a worker account; bounded, so a
        // slow volume never holds the start (the state then stays retryable `NotLoaded`).
        await OpenCodeWorkTargets.shared.ensureLoaded(within: OpenCodeWorkTargets.startDeadline)
        // Removed Claude accounts keep their provider only once their folders are read (TC#102).
        await ClaudeRetiredAccounts.load()
        await configureResourceRuntime()
        await accountController.bootstrap()
        Task { await bootstrapUsage() }
        await orchestration?.bootstrap()
        await migrateAccountWorkReserves()
        await configureAutomationInputs()
        await bootstrapWorkspace()
        guard didBootstrapWorkspace else { return }
        windowRegistry.markReady(currentWindowID)
        configureLiveAutomationInputs()
        startAutomationIfReady()
    }
}
