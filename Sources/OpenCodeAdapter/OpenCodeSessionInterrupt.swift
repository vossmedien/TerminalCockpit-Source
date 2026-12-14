import Darwin
import Foundation

/// Ends a running turn on the worker's own OpenCode server (review 7, open question 1). Stopping a
/// tile only ends its TUI; the server keeps the turn. The documented route is
/// `POST /api/session/{id}/interrupt`; it runs through the tile's own environment, so it reaches the
/// tile's server, never another session's.
public enum OpenCodeSessionInterrupt {
    public static let timeout: TimeInterval = 10

    /// Blocking; call it off the main thread. True when the server accepted the interrupt.
    @discardableResult
    public static func stop(
        sessionID: String, executable: URL, environment: [String: String], directory: URL,
        timeout: TimeInterval = OpenCodeSessionInterrupt.timeout,
    ) -> Bool {
        guard sessionID.hasPrefix("ses_") else { return false }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["api", "POST", "/api/session/\(sessionID)/interrupt"]
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let end = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < end {
            usleep(50000)
        }
        guard !process.isRunning else {
            process.terminate()
            usleep(200_000)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            return false
        }
        return process.terminationStatus == 0
    }
}
