import Darwin
import Foundation

/// One subscription login as card, runtime switch and `cockpit_accounts` read it. A missing read is
/// `unreadable`, never an earlier "signed in"; a past `loginExpiresAt` is expired whatever `loggedIn` says.
public enum ClaudeLoginState: Equatable, Sendable {
    case signedIn(expiresAt: Date?)
    /// Signed in, but the login ends within `warningLead`.
    case expiringSoon(expiresAt: Date)
    case expired(at: Date?)
    case signedOut
    case unreadable

    public static let warningLead: TimeInterval = 3 * 24 * 60 * 60

    public init(_ status: ClaudeAuthStatus?, now: Date) {
        guard let status else {
            self = .unreadable
            return
        }
        if let end = status.loginExpiresAt, end <= now {
            self = .expired(at: end)
        } else if !status.loggedIn {
            self = .signedOut
        } else if let end = status.loginExpiresAt, end.timeIntervalSince(now) <= Self.warningLead {
            self = .expiringSoon(expiresAt: end)
        } else {
            self = .signedIn(expiresAt: status.loginExpiresAt)
        }
    }

    /// Signed in, but the end is within `warningLead`: the card offers "Anmelden" ahead of it.
    public var expiresSoon: Bool {
        if case .expiringSoon = self {
            return true
        }
        return false
    }

    /// Only a confirmed, unexpired login takes work.
    public var isUsable: Bool {
        switch self {
        case .signedIn, .expiringSoon: true
        case .expired, .signedOut, .unreadable: false
        }
    }
}

/// Sign-in state and browser sign-in of Claude Code, per configuration directory. The default
/// directory is the user's existing `~/.claude`; isolated accounts get their own directory.
public enum ClaudeAuth {
    public static func accountsDirectory(accountID: UUID) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(
            path: "Library/Application Support/Terminal Cockpit/Accounts/\(accountID.uuidString)/ClaudeConfig",
            directoryHint: .isDirectory,
        )
    }

    public static func prepareDirectory(accountID: UUID) throws -> URL {
        let directory = accountsDirectory(accountID: accountID)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let user = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".claude", directoryHint: .isDirectory)
        inheritUserConfiguration(into: directory, from: user)
        return directory
    }

    /// An isolated account reads the user's own global instructions and skills: without them 8 of 9
    /// Cockpit Claude accounts ran without the global rules (17.10.2026). Links only what is missing.
    static func inheritUserConfiguration(into directory: URL, from user: URL) {
        for name in ["CLAUDE.md", "skills"] {
            let source = user.appending(path: name), target = directory.appending(path: name)
            guard FileManager.default.fileExists(atPath: source.path),
                  (try? FileManager.default.destinationOfSymbolicLink(atPath: target.path)) == nil,
                  !FileManager.default.fileExists(atPath: target.path) else { continue }
            try? FileManager.default.createSymbolicLink(at: target, withDestinationURL: source)
        }
    }

    public static func status(
        configurationDirectory: URL?, environment: [String: String],
    ) async -> ClaudeAuthStatus? {
        // `auth status` exits 1 when signed out but still prints its JSON: read the output, not the exit code.
        // Before, that read was nil and the card kept the last "signed in" (TC#98).
        guard let output = await run(
            ["auth", "status", "--json"], configurationDirectory, environment, 30, acceptsFailure: true,
        ) else { return nil }
        return parseStatus(output)
    }

    /// The JSON of `claude auth status --json`; nil when it is not that document.
    public static func parseStatus(_ output: Data) -> ClaudeAuthStatus? {
        try? JSONDecoder().decode(ClaudeAuthStatus.self, from: output)
    }

    /// The login as every surface reads it, from a fresh `auth status` read.
    public static func loginState(
        configurationDirectory: URL?, environment: [String: String], now: @Sendable () -> Date = Date.init,
    ) async -> ClaudeLoginState {
        let status = await status(configurationDirectory: configurationDirectory, environment: environment)
        return ClaudeLoginState(status, now: now())
    }

    /// Session and weekly limits of the plan without a model call: the structured `get_usage`
    /// answer first, Claude's `/usage` text when that is unsupported, slow, malformed or crossed an
    /// account switch.
    public static func usage(
        configurationDirectory: URL?,
        environment: [String: String],
    ) async -> ClaudeUsageSnapshot? {
        if let structured = await ClaudeStructuredUsage.read(
            configurationDirectory: configurationDirectory, environment: environment,
        ) {
            return structured
        }
        return await usageText(configurationDirectory: configurationDirectory, environment: environment)
    }

    static func usageText(
        configurationDirectory: URL?,
        environment: [String: String],
    ) async -> ClaudeUsageSnapshot? {
        guard let output = await run(
            ["-p", "/usage", "--output-format", "json", "--no-session-persistence"], configurationDirectory,
            environment,
            90,
        ),
            let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any],
            let text = object["result"] as? String
        else { return nil }
        return ClaudeUsageSnapshot(usageText: text, capturedAt: Date())
    }

    /// Opens the browser sign-in and waits until it completes (at most ten minutes).
    public static func login(configurationDirectory: URL?, environment: [String: String]) async -> Bool {
        await run(["auth", "login"], configurationDirectory, environment, 600) != nil
    }

    private static func run(
        _ arguments: [String], _ directory: URL?, _ environment: [String: String], _ timeout: TimeInterval,
        acceptsFailure: Bool = false,
    ) async -> Data? {
        guard let executable = ClaudeExecutableLocator.locate(environment: environment) else { return nil }
        return await runCommand(
            executable: executable, arguments: arguments, directory: directory, environment: environment,
            timeout: timeout, acceptsFailure: acceptsFailure,
        )
    }

    /// Runs one Claude CLI command on a non-cooperative GCD thread while draining stdout concurrently
    /// so CLIs that flush or exceed the kernel pipe buffer (such as `claude auth status --json` in
    /// 2.1.339) never deadlock until timeout and never pin Swift Concurrency's cooperative thread pool.
    static func runCommand(
        executable: URL, arguments: [String], directory: URL?, environment: [String: String],
        timeout: TimeInterval, acceptsFailure: Bool = false,
    ) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = runCommandBlocking(
                    executable: executable, arguments: arguments, directory: directory,
                    environment: environment, timeout: timeout, acceptsFailure: acceptsFailure,
                )
                continuation.resume(returning: result)
            }
        }
    }

    private static func runCommandBlocking(
        executable: URL, arguments: [String], directory: URL?, environment: [String: String],
        timeout: TimeInterval, acceptsFailure: Bool,
    ) -> Data? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var launchEnvironment = ClaudeHostEnvironment.clean(environment)
        if let directory {
            launchEnvironment["CLAUDE_CONFIG_DIR"] = directory.path
        } else {
            launchEnvironment.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        }
        process.environment = launchEnvironment
        let output = Pipe()
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // The pipe closes with the command, not with the last reference: an autorelease pool can
        // keep that until its thread idles (TC#120). A failed start leaves both ends open.
        do { try process.run() } catch {
            try? output.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            return nil
        }
        try? output.fileHandleForWriting.close()
        defer { try? output.fileHandleForReading.close() }
        guard let data = drainOutput(
            descriptor: output.fileHandleForReading.fileDescriptor, process: process,
            exited: exited, timeout: timeout,
        ) else { return nil }
        return process.terminationStatus == 0 || acceptsFailure ? data : nil
    }

    private static func drainOutput(
        descriptor: Int32, process: Process, exited: DispatchSemaphore, timeout: TimeInterval,
    ) -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65536), postExitDeadline: Date?
        var hasExited = false, reachedEOF = false, readFailed = false
        var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        while Date() < (postExitDeadline ?? deadline) {
            if !hasExited, exited.wait(timeout: .now()) == .success {
                hasExited = true
                postExitDeadline = min(deadline, Date().addingTimeInterval(2))
            }
            let remaining = max(0, (postExitDeadline ?? deadline).timeIntervalSinceNow)
            let waitMillis = hasExited ? 0 : Int32(min(100, max(1, Int(remaining * 1000))))
            let ready = poll(&request, 1, waitMillis)
            if ready == 0 {
                if hasExited {
                    reachedEOF = true
                    break
                }
                continue
            }
            let count = ready > 0 ? Darwin.read(descriptor, &buffer, buffer.count) : -1
            if count > 0 {
                data.append(contentsOf: buffer[..<count])
            } else if count == 0 {
                reachedEOF = true
                break
            } else if errno != EINTR {
                readFailed = true
                break
            }
        }
        let finished = finishDrainedProcess(process, exited: exited, hasExited: hasExited, deadline: deadline)
        return finished && reachedEOF && !readFailed ? data : nil
    }

    private static func finishDrainedProcess(
        _ process: Process, exited: DispatchSemaphore, hasExited: Bool, deadline: Date,
    ) -> Bool {
        if !hasExited, process.isRunning {
            let remaining = max(0, deadline.timeIntervalSinceNow)
            _ = exited.wait(timeout: .now() + remaining)
        }
        if process.isRunning {
            process.terminate()
            if exited.wait(timeout: .now() + .milliseconds(200)) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + .seconds(2))
            }
            return false
        }
        return true
    }
}
