import Foundation

public struct RemoteCommandError: Error, Equatable, CustomStringConvertible {
    public let command: String
    public let status: Int32

    public var description: String {
        "\(command) exited with \(status)"
    }
}

/// Runs `ssh`, `git` and `rsync` on this Mac without a shell. Output is returned, never logged:
/// it may name paths, but the commands here never carry a secret.
public struct RemoteCommandRunner: Sendable {
    public let site: RemoteHostSite

    public init(site: RemoteHostSite) {
        self.site = site
    }

    /// Options for every short `ssh` call: no prompt, quick failure, a dead link noticed within 30 s;
    /// the user's own multiplexing stays.
    static let sshOptions = [
        "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3",
    ]
    /// Upper bound for any one command; the first push of a large repository stays well inside it.
    static let timeout: TimeInterval = 1800

    /// Runs `script` with `/bin/sh` on the other Mac; `arguments` arrive as `$1`, `$2`, … unchanged.
    @discardableResult
    public func remote(_ script: String, _ arguments: [String] = [], input: Data? = nil) throws -> String {
        let quoted = (["sh", "-c", script, "remote"] + arguments).map(Self.shellQuoted).joined(separator: " ")
        return try run("/usr/bin/ssh", Self.sshOptions + [site.destination, quoted], input: input, label: "ssh")
    }

    @discardableResult
    public func git(_ arguments: [String], in directory: String) throws -> String {
        try run("/usr/bin/git", ["-C", directory] + arguments, label: "git \(arguments.first ?? "")")
    }

    /// Each command drains its own autorelease pool: the callers run many commands in one block of a
    /// serial queue, whose pool kept every command's pipes until the queue idled (candidate 1952).
    @discardableResult
    public func run(_ path: String, _ arguments: [String], input: Data? = nil, label: String) throws -> String {
        try autoreleasepool {
            try runCommand(path, arguments, input: input, label: label)
        }
    }

    private func runCommand(_ path: String, _ arguments: [String], input: Data?, label: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let output = Pipe()
        let stdin = input == nil ? nil : Pipe()
        guard output.hasHandles, stdin?.hasHandles != false else { throw POSIXError(.EMFILE) }
        // Closed here, not with the last reference: the watchdog's timer still holds the process.
        defer { try? output.fileHandleForReading.close() }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = stdin ?? FileHandle.nullDevice
        try process.run()
        let watchdog = RemoteCommandWatchdog(process, after: Self.timeout)
        defer { watchdog.cancel() }
        if let input, let stdin {
            DispatchQueue.global(qos: .utility).async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw RemoteCommandError(command: label, status: process.terminationStatus)
        }
        return String(bytes: data, encoding: .utf8) ?? ""
    }

    /// Quotes one word for a POSIX shell.
    public static func shellQuoted(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Ends a command that outlives its bound. Cancelling lets go of the process at once: a cancelled
/// `asyncAfter` item kept it, and with it the open output pipe, until the whole bound had passed —
/// one descriptor per command for 30 minutes, until the app had none left (TC#120).
struct RemoteCommandWatchdog {
    private let timer: DispatchSourceTimer

    init(_ process: Process, after timeout: TimeInterval) {
        timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            if process.isRunning {
                process.terminate()
            }
        }
        timer.resume()
    }

    func cancel() {
        timer.cancel()
    }
}

extension Pipe {
    /// False once the process has no descriptor left: `Pipe()` then comes back without handles, and
    /// `write(contentsOf:)` on such a handle crashes inside Foundation instead of failing (TC#120).
    var hasHandles: Bool {
        value(forKey: "fileHandleForReading") != nil && value(forKey: "fileHandleForWriting") != nil
    }
}
