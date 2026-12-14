import Darwin
import Foundation
@preconcurrency import SwiftTerm
import TerminalAPI

public extension SwiftTermSession {
    /// Reloads the same terminal presentation without starting a CLI or changing its binding.
    /// Hosted terminals first reopen their retained key and validate its original PID, then
    /// rebuild their renderer from the attached PTY's recorded output. Local terminals retain
    /// the legacy size nudge because no independent host session exists to reopen.
    func refreshSurface() async throws {
        guard isRunning, remoteAttach == nil else { throw TerminalError.notRunning }
        if let hostedSession {
            try reloadHostedSurface(hostedSession)
            return
        }
        try await refreshLocalSurface()
    }

    private func reloadHostedSurface(
        _ binding: (key: String, processIdentifier: Int32, reattached: Bool, remote: HostedRemoteProcess?),
    ) throws {
        guard let host = binding.remote?.client ?? host else { throw HostClientError.unavailable }
        let proxyPID = terminalView.process.shellPid
        let descriptor = terminalView.process.childfd
        let stream = terminalView.hostStream
        guard let reopened = try host.reopen(key: binding.key),
              reopened.processIdentifier == binding.remote?.process ?? binding.processIdentifier,
              isRunning,
              terminalView.process.shellPid == proxyPID,
              terminalView.process.childfd == descriptor,
              terminalView.hostStream === stream,
              hostedSession?.key == binding.key,
              hostedSession?.processIdentifier == binding.processIdentifier
        else { throw TerminalError.notRunning }

        // `reopen` never starts a process. Do not inject its full ring into the existing parser:
        // the live attach client already owns that stream and duplicating it would alter the
        // visible CLI input. The local bounded trace is the exact attached presentation to reload.
        hostedSession = (binding.key, binding.processIdentifier, true, binding.remote)
        terminalView.reloadRendererFromRecordedOutput()
    }

    private func refreshLocalSurface() async throws {
        let proxyPID = terminalView.process.shellPid
        let descriptor = terminalView.process.childfd
        func stillAttached() -> Bool {
            isRunning && terminalView.process.shellPid == proxyPID
                && terminalView.process.childfd == descriptor && hostedSession == nil
        }
        var smaller = terminalView.getWindowSize()
        smaller.ws_row = smaller.ws_row > 1 ? smaller.ws_row - 1 : smaller.ws_row + 1
        guard PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: descriptor, windowSize: &smaller) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        // Restore on cancellation too, but never resize a replacement attachment.
        defer {
            if stillAttached() {
                var current = terminalView.getWindowSize()
                _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: descriptor, windowSize: &current)
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        guard stillAttached() else { throw TerminalError.notRunning }
        var current = terminalView.getWindowSize()
        guard PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: descriptor, windowSize: &current) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        terminalView.disableMetalRenderer()
        terminalView.activateMetalRenderer()
        terminalView.needsDisplay = true
    }
}
