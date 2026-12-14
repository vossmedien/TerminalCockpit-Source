import Darwin
import Foundation

/// The sessions one OpenCode server drives right now (K3, 18.11.2026). `GET /api/session/active`
/// answers with the foreground executions of this very server process as the keys of `{"data": {…}}`
/// (OpenCode 2.3.0, probed in a lab home: `{"data":{"ses_…":{"type":"running"}}}`, empty after the
/// interrupt). The call runs through the caller's environment, so it reaches that tile's server.
///
/// `opencode api` boots a server when none runs: call it only after `OpenCodeServiceCommand.state`
/// proved a running service in the same registry.
public enum OpenCodeActiveSessions {
    /// Blocking; call it off the main thread. Nil when the server did not answer by `deadline` or the
    /// answer is unreadable; never read that as "none".
    public static func read(
        executable: URL, environment: [String: String], directory: URL, deadline: Date,
    ) -> [String]? {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["api", "GET", "/api/session/active"]
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        while process.isRunning, Date() < deadline {
            usleep(20000)
        }
        guard !process.isRunning else {
            process.terminate()
            usleep(200_000)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            return nil
        }
        guard process.terminationStatus == 0, let data = try? output.fileHandleForReading.readToEnd()
        else { return nil }
        return parse(data)
    }

    /// The session ids of an answer, sorted. Nil for anything but `{"data": {…}}`.
    public static func parse(_ answer: Data) -> [String]? {
        guard let object = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any],
              let sessions = object["data"] as? [String: Any] else { return nil }
        return sessions.keys.sorted()
    }
}
