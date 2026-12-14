import TerminalAPI

extension CockpitRootView {
    func refreshTerminalSurface(for session: WorkspaceSession) {
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning else {
            showSessionError(TerminalError.notRunning)
            return
        }
        Task { @MainActor in
            do {
                try await runtime.lifecycle.refreshSurface()
            } catch {
                showSessionError(error)
            }
        }
    }
}
