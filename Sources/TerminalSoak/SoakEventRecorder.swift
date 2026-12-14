import TerminalAPI

@MainActor
final class SoakEventRecorder: TerminalSessionDelegate {
    private(set) var didTerminate = false

    func terminalSession(_: any TerminalSession, didReceive event: TerminalEvent) {
        if case .terminated = event {
            didTerminate = true
        }
    }
}
