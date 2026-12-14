import Darwin
import Foundation

/// One quota window reported by `agy usage` (piped TSV format).
public struct AntigravityQuotaWindow: Equatable, Sendable {
    public let group: String
    public let label: String
    public let remainingPercent: Double
    public let usedPercent: Double
    public let resetsAt: Date?

    public init(group: String, label: String, remainingPercent: Double, resetsAt: Date?) {
        let clamped = min(100, max(0, remainingPercent))
        self.group = group
        self.label = label
        self.remainingPercent = clamped
        usedPercent = 100 - clamped
        self.resetsAt = resetsAt
    }

    public var durationMinutes: Int? {
        let lower = label.lowercased()
        if lower.contains("five hour") || lower.contains("5 hour") {
            return 300
        }
        if lower.contains("weekly") || lower.contains("week") {
            return 10080
        }
        return nil
    }
}

/// Parsed output of `agy usage`.
public struct AntigravityUsageReport: Equatable, Sendable {
    public let windows: [AntigravityQuotaWindow]
    public let fetchedAt: Date

    public init(windows: [AntigravityQuotaWindow], fetchedAt: Date = Date()) {
        self.windows = windows
        self.fetchedAt = fetchedAt
    }

    public var geminiFiveHour: AntigravityQuotaWindow? {
        windows.first { $0.group.localizedCaseInsensitiveContains("gemini") && $0.durationMinutes == 300 }
    }

    public var geminiWeekly: AntigravityQuotaWindow? {
        windows.first { $0.group.localizedCaseInsensitiveContains("gemini") && $0.durationMinutes == 10080 }
    }

    /// Secondary model pools (e.g. Claude/GPT via Antigravity) that have an active reset date.
    public var extraWindows: [AntigravityQuotaWindow] {
        windows.filter { window in
            !window.group.localizedCaseInsensitiveContains("gemini") && window.resetsAt != nil
        }
    }
}

/// Sign-in and quota state observed by running `agy usage` for one account.
public enum AntigravityAuthState: Equatable, Sendable {
    case cliMissing
    case signedOut
    case signedIn(AntigravityUsageReport)
    case unreadable(String)

    public var isSignedIn: Bool {
        if case .signedIn = self {
            return true
        }
        return false
    }
}

/// One model listed by `agy models`.
public struct AntigravityLiveModel: Equatable, Identifiable, Sendable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

/// Pure parser for non-TTY `agy usage` output.
public enum AntigravityUsageParser {
    public static func parse(
        stdout: String,
        stderr: String,
        exitCode: Int32,
        now: Date = Date(),
    ) -> AntigravityAuthState {
        let combined = (stdout + "\n" + stderr).lowercased()
        if exitCode != 0 {
            if combined.contains("please sign in") || combined.contains("not signed in") {
                return .signedOut
            }
            let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return .unreadable(message.isEmpty ? (fallback.isEmpty ? "Exit \(exitCode)" : fallback) : message)
        }
        let windows = stdout
            .split(whereSeparator: \.isNewline)
            .compactMap { parseLine(String($0)) }
        guard !windows.isEmpty else {
            if combined.contains("please sign in") {
                return .signedOut
            }
            return .unreadable("Keine Kontingentdaten in `agy usage`.")
        }
        return .signedIn(AntigravityUsageReport(windows: windows, fetchedAt: now))
    }

    private static func parseLine(_ line: String) -> AntigravityQuotaWindow? {
        let columns = line.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
        guard columns.count >= 3 else { return nil }
        let percentText = columns[2].replacingOccurrences(of: "%", with: "")
        guard let remaining = Double(percentText) else { return nil }
        let reset = columns.count >= 4 ? parseResetDate(columns[3]) : nil
        return AntigravityQuotaWindow(
            group: columns[0], label: columns[1], remainingPercent: remaining, resetsAt: reset,
        )
    }

    /// Epoch 0 (`1970-01-01T00:00:00Z`) means the CLI has no active reset for that bucket.
    private static func parseResetDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        guard let date, date.timeIntervalSince1970 > 86400 else { return nil }
        return date
    }
}

/// Pure parser for non-TTY `agy models` output (`<id>\t<display name>`).
public enum AntigravityModelParser {
    public static func parse(_ stdout: String) -> [AntigravityLiveModel] {
        var seen = Set<String>()
        var result: [AntigravityLiveModel] = []
        for rawLine in stdout.split(whereSeparator: \.isNewline) {
            let columns = rawLine.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            guard columns.count >= 2 else { continue }
            let id = columns[0], title = columns[1]
            guard !id.isEmpty, !id.contains(" "), !title.isEmpty, seen.insert(id).inserted else { continue }
            result.append(AntigravityLiveModel(id: id, displayName: title))
        }
        return result
    }
}

/// Executes bounded read-only `agy` probes (`usage` and `models`) off the main actor.
public enum AntigravityCLIProbe {
    public static func readUsage(
        isolatedHome: URL?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 15,
    ) -> AntigravityAuthState {
        guard let executable = AntigravityExecutableLocator.locate(environment: environment) else {
            return .cliMissing
        }
        let env = probeEnvironment(isolatedHome: isolatedHome, base: environment)
        guard let result = run(executable: executable, arguments: ["usage"], environment: env, timeout: timeout) else {
            return .unreadable("Zeitüberschreitung bei `agy usage`.")
        }
        return AntigravityUsageParser.parse(
            stdout: result.stdout, stderr: result.stderr, exitCode: result.exitCode,
        )
    }

    public static func listModels(
        isolatedHome: URL?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 15,
    ) -> [AntigravityLiveModel] {
        guard let executable = AntigravityExecutableLocator.locate(environment: environment) else {
            return []
        }
        let env = probeEnvironment(isolatedHome: isolatedHome, base: environment)
        guard let result = run(executable: executable, arguments: ["models"], environment: env, timeout: timeout),
              result.exitCode == 0
        else { return [] }
        return AntigravityModelParser.parse(result.stdout)
    }

    static func probeEnvironment(isolatedHome: URL?, base: [String: String]) -> [String: String] {
        var env = base
        if let isolatedHome {
            env["HOME"] = isolatedHome.path
        }
        env["NO_COLOR"] = "1"
        return env
    }

    private struct ProcessOutput {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
    ) -> ProcessOutput? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let outBox = PipeBox(), errBox = PipeBox()
        guard (try? process.run()) != nil else {
            closePipes([outPipe, errPipe])
            return nil
        }
        Thread { outBox.read(outPipe.fileHandleForReading) }.start()
        Thread { errBox.read(errPipe.fileHandleForReading) }.start()
        guard waitForExit(process, timeout: timeout) else { return nil }
        outBox.wait()
        errBox.wait()
        return ProcessOutput(
            exitCode: process.terminationStatus,
            stdout: String(bytes: outBox.bytes, encoding: .utf8) ?? "",
            stderr: String(bytes: errBox.bytes, encoding: .utf8) ?? "",
        )
    }

    private static func waitForExit(_ process: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            usleep(20000)
        }
        if process.isRunning {
            process.terminate()
            usleep(200_000)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            return false
        }
        process.waitUntilExit()
        return true
    }

    private static func closePipes(_ pipes: [Pipe]) {
        for pipe in pipes {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
    }
}

private final class PipeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    private var done = false

    func read(_ handle: FileHandle) {
        let data = (try? handle.readToEnd()) ?? Data()
        try? handle.close()
        lock.lock()
        storage = data
        done = true
        lock.unlock()
    }

    func wait() {
        let end = Date().addingTimeInterval(0.5)
        while !isDone, Date() < end {
            usleep(10000)
        }
    }

    private var isDone: Bool {
        lock.lock()
        defer { lock.unlock() }
        return done
    }

    var bytes: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
