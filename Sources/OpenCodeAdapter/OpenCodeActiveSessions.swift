import Darwin
import Foundation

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
