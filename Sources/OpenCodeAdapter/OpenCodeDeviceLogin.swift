import Foundation

/// The code and address the OpenCode CLI prints for its device login.
public struct OpenCodeDeviceChallenge: Equatable, Sendable {
    public let userCode: String
    public let verificationURL: URL

    public init(userCode: String, verificationURL: URL) {
        self.userCode = userCode
        self.verificationURL = verificationURL
    }
}

/// Runs `opencode auth login opencode --method device` in the account's isolated home, so the Go
/// plan's login lands in the Cockpit profile instead of the user's own `~`. The CLI prints a code
/// and a URL, then waits for the browser approval; no interactive terminal is needed.
public enum OpenCodeDeviceLogin {
    public static let arguments = ["auth", "login", "opencode", "--method", "device", "--standalone"]

    /// The login needs the isolated home and the CLI's own variables, but no worker config. The same
    /// allowlist as every other OpenCode process keeps foreign provider keys out.
    public static func environment(home: URL, base: [String: String]) -> [String: String] {
        var environment = OpenCodeEnvironment.base(base)
        let path = home.standardizedFileURL.path
        environment["HOME"] = path
        environment["XDG_CONFIG_HOME"] = path + "/.config"
        environment["XDG_DATA_HOME"] = path + "/.local/share"
        environment["XDG_CACHE_HOME"] = path + "/.cache"
        environment["XDG_STATE_HOME"] = path + "/.local/state"
        environment["OPENCODE_DISABLE_AUTOUPDATE"] = "1"
        environment["OPENCODE_DISABLE_CLAUDE_CODE"] = "1"
        return environment
    }

    /// Starts the login and reports the challenge once, as soon as both code and URL are readable.
    /// Returns true when the CLI exits successfully (the user approved in the browser). Cancelling
    /// the calling task ends exactly this call's own CLI process (SIGTERM; the CLI answers
    /// "Cancelled", probed with 2.2.5 on 3.11.2026) and returns false.
    public static func start(
        executable: URL, home: URL, baseEnvironment: [String: String],
        challenge: @escaping @Sendable (OpenCodeDeviceChallenge) -> Void,
    ) async -> Bool {
        let environment = environment(home: home, base: baseEnvironment)
        let running = RunningLogin()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                process.environment = environment
                process.standardInput = FileHandle.nullDevice
                let output = Pipe()
                process.standardOutput = output
                process.standardError = output
                // The pipe closes with the command, not with the last reference (TC#120); a login that
                // never started leaves both ends open.
                guard running.launch(process) else {
                    try? output.fileHandleForReading.close()
                    try? output.fileHandleForWriting.close()
                    return false
                }
                defer { try? output.fileHandleForReading.close() }
                var buffer = ""
                var announced = false
                while true {
                    let data = output.fileHandleForReading.availableData
                    guard !data.isEmpty else { break }
                    buffer += String(bytes: data, encoding: .utf8) ?? ""
                    if !announced, let value = parseChallenge(buffer) {
                        announced = true
                        challenge(value)
                    }
                }
                process.waitUntilExit()
                return process.terminationStatus == 0 && !running.isCancelled
            }.value
        } onCancel: {
            running.cancel()
        }
    }

    /// True when the isolated home already holds a login (`opencode auth list` names a stored one).
    public static func isAuthenticated(
        executable: URL, home: URL, baseEnvironment: [String: String],
    ) async -> Bool {
        let environment = environment(home: home, base: baseEnvironment)
        return await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["auth", "list", "--standalone"]
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            do {
                try process.run()
            } catch {
                try? output.fileHandleForReading.close()
                try? output.fileHandleForWriting.close()
                return false
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            try? output.fileHandleForReading.close()
            process.waitUntilExit()
            let text = String(bytes: data, encoding: .utf8) ?? ""
            return text.localizedCaseInsensitiveContains("stored")
        }.value
    }

    /// Reads the code and URL out of the CLI's output; ANSI control sequences are ignored.
    public static func parseChallenge(_ output: String) -> OpenCodeDeviceChallenge? {
        let clean = output.replacingOccurrences(
            of: "\u{001B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression,
        )
        guard let codeRange = clean.range(of: "Enter code:") else { return nil }
        let code = clean[codeRange.upperBound...].drop { $0 == " " || $0 == "│" || $0 == "●" }
            .prefix { $0.isLetter || $0.isNumber || $0 == "-" }
        guard code.count >= 4, let urlRange = clean.range(of: "https://opencode.ai/console/device") else {
            return nil
        }
        let address = clean[urlRange.lowerBound...].prefix { !$0.isWhitespace && !$0.isNewline }
        guard let url = URL(string: String(address)) else { return nil }
        return .init(userCode: String(code), verificationURL: url)
    }
}

/// The one CLI process of a login call. Launch and cancel share a lock, so a cancel that arrives
/// before the launch prevents it, and a later one terminates exactly this process, nothing else.
private final class RunningLogin: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func launch(_ process: Process) -> Bool {
        lock.withLock {
            guard !cancelled, (try? process.run()) != nil else { return false }
            self.process = process
            return true
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if let process, process.isRunning {
                process.terminate()
            }
        }
    }
}
