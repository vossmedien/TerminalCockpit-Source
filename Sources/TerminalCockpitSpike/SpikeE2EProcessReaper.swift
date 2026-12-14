import Darwin
import Foundation
import TerminalAPI

@MainActor
enum SpikeE2EProcessReaper {
    static func waitUntilReaped(
        processIdentifier: Int32,
        session: any TerminalSession,
        timeout: Duration,
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if !session.isRunning, session.processIdentifier == nil, hasNoWaitableChild(processIdentifier) {
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw SpikeE2EFailureCode.processNotReaped
    }

    private static func hasNoWaitableChild(_ processIdentifier: Int32) -> Bool {
        var status: Int32 = 0
        errno = 0
        let result = waitpid(processIdentifier, &status, WNOHANG)
        if result == -1 {
            return errno == ECHILD
        }
        return result == processIdentifier
    }
}
