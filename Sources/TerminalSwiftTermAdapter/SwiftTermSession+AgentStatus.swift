import TerminalAPI

extension SwiftTermSession: TerminalProgramStatusReporting {
    public func setProgramStatusHandler(_ handler: (@MainActor (String) -> Void)?) {
        terminalView.setProgramStatusHandler(handler)
    }
}
