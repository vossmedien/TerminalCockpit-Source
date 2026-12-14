import Foundation

/// The token of the user's GitHub CLI login (`gh auth token`): the fallback after GitHub rejected the
/// stored token and no newer token file replaced it, so a valid `gh` login keeps the lanes alive instead
/// of "Board-Token ungültig" without a way out. `gh` reads its own keychain item, so no dialog shows. The
/// process gets a fixed environment (no inherited `GH_TOKEN`), a deadline and no input; its output is
/// never logged. Call it off the main thread.
public enum BoardCLIToken {
    static let executables = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]

    public static func current(deadline: TimeInterval = 5) -> String? {
        current(deadline: deadline, candidates: executables)
    }

    static func current(deadline: TimeInterval = 5, candidates: [String]) -> String? {
        guard let gh = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gh)
        process.arguments = ["auth", "token", "--hostname", "github.com"]
        process.environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path, "PATH": "/usr/bin:/bin",
            "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1",
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        // The pipe closes with the command, not with the last reference: the caller's autorelease pool
        // can keep that until its thread idles (TC#120). A failed start leaves both ends open.
        do { try process.run() } catch {
            try? output.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            return nil
        }
        defer { try? output.fileHandleForReading.close() }
        guard exited.wait(timeout: .now() + deadline) == .success else {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return token(in: data)
    }

    /// The `gh` login's token, kept only after a board read with it succeeded: a login without project rights
    /// (no `read:project`, SSO) answers without 401 and must never overwrite the item, or a later token file
    /// could no longer replace it. `keep` stores it (`replaceRejectedToken(withCLIToken:)`).
    public static func adopt(
        configuration: GitHubBoardConfiguration, transport: any BoardHTTPTransport = URLSessionBoardTransport(),
        cliToken: @escaping @Sendable () -> String? = { current() },
        keep: @escaping @Sendable (String) -> Bool = {
            KeychainBoardTokenSource().replaceRejectedToken(withCLIToken: $0)
        },
    ) async -> Bool {
        guard let token = await Task.detached(operation: cliToken).value else { return false }
        let probe = GitHubBoardAdapter(configuration: configuration, transport: transport, tokenSource: Probe(token))
        guard await (try? probe.items()) != nil else { return false }
        return await Task.detached { keep(token) }.value
    }

    /// A token held only in memory: the `gh` token is probed with a board read before the keychain keeps
    /// it, so a login without project rights never replaces the item.
    public struct Probe: BoardTokenSource {
        let value: String

        public init(_ value: String) {
            self.value = value
        }

        public func token() async throws -> String {
            value
        }
    }

    /// One plausible token line: at most 1 KiB, at least 20 characters, no whitespace inside.
    static func token(in data: Data) -> String? {
        guard data.count <= 1024,
              let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.count >= 20, !value.contains(where: \.isWhitespace) else { return nil }
        return value
    }
}
