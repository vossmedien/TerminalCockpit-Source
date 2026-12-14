import TerminalAPI

public extension TerminalLifecycleController {
    /// Presentation recovery, never a stop/start or a work submission.
    func refreshSurface() async throws {
        guard session.isRunning else { throw TerminalError.notRunning }
        try await session.refreshSurface()
        session.focus()
    }
}
