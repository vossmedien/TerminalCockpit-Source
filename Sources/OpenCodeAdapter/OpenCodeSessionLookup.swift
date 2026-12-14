import Darwin
import Foundation

/// The native identity of an OpenCode tile's conversation: its session and the user message that
/// carried the Cockpit's first input. Read with the CLI's own `session list --format json` and
/// `session export <id>` (2.x, 23.10.2026), never from OpenCode's storage files. The one-command
/// `export <id>` of 1.19.3 remains as a fallback for an older CLI.
public struct OpenCodeSessionIdentity: Equatable, Sendable {
    public let sessionID: String
    public let firstUserMessageID: String
}

public enum OpenCodeSessionLookup {
    /// The newest session in `directory` created at or after `since`. Each worker has its own worktree,
    /// so the folder identifies the session even when several workers share the account's home.
    static func session(in list: Data, directory: String, since: Date) -> String? {
        struct Entry: Decodable {
            let id: String
            let directory: String
            let created: Double
        }
        let entries = (try? JSONDecoder().decode([Entry].self, from: list)) ?? []
        let floor = since.timeIntervalSince1970 * 1000
        // OpenCode records the resolved directory; `/tmp` and `/var` are symlinks to `/private/...`,
        // so the same folder must compare by its resolved path (the lab proved this).
        let wanted = Self.resolvedPath(directory)
        return entries.filter { Self.resolvedPath($0.directory) == wanted && $0.created >= floor }
            .max { $0.created < $1.created }?.id
    }

    private static func resolvedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// The first user message, if its text starts like `expected` (the Cockpit's brief): only then did
    /// this conversation receive exactly that input. Reads both the 1.19.3 shape (`info`/`parts`) and
    /// the 2.x shape (`type`/`text`).
    static func firstUserMessage(in export: Data, expected: String) -> String? {
        let prefix = String(expected.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard !prefix.isEmpty else { return nil }
        if let legacy = try? JSONDecoder().decode(OpenCodeExport.self, from: export),
           let first = legacy.messages.first(where: { $0.info.role == "user" }) {
            let text = first.parts.compactMap { $0.type == "text" ? $0.text : nil }.joined()
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(prefix) {
                return first.info.id
            }
        }
        guard let current = try? JSONDecoder().decode(OpenCodeExportV2.self, from: export),
              let first = current.messages.first(where: { $0.type == "user" }),
              let text = first.visibleText,
              text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(prefix) else { return nil }
        return first.id
    }

    /// True only when the turn really ended: an assistant message the server marked completed, or the
    /// session's own idle message. An assistant text that merely started streaming is not a completed
    /// turn; the goal command waits for the end, not for the first token (review 8, point 4).
    public static func hasCompletedTurn(in export: Data) -> Bool {
        if let current = try? JSONDecoder().decode(OpenCodeExportV2.self, from: export) {
            if current.messages.contains(where: { $0.type == "idle" }) {
                return true
            }
            return current.messages.contains {
                $0.type == "assistant" && $0.time?.completed != nil && $0.visibleText != nil
            }
        }
        if let legacy = try? JSONDecoder().decode(OpenCodeExport.self, from: export) {
            return legacy.messages.contains { message in
                message.info.role == "assistant"
                    && message.parts.contains { $0.type == "text" && $0.text?.isEmpty == false }
            }
        }
        return false
    }

    /// A provider limit of the **current** turn, read only from the turn's structured error fields:
    /// the assistant message the server marked `error` and the session's idle message. Brief text,
    /// user text, assistant text and tool output are never searched, so a prompt that merely mentions
    /// "429" starts nothing (review 8, point 8). A real `status: 429` and the provider's limit error
    /// types are recognised.
    ///
    /// Only the turn after the **last user message** counts: an older 429 in the history is history,
    /// and re-reading it would mark a session limited again after it ran on or after an episode ended
    /// (review 1). Inside that turn every outcome message counts, so a shape where an `idle` without
    /// error follows the failed assistant message still reports the limit (review D). Returned is the
    /// marker of that error — its native message id — so the caller notes one limit exactly once.
    public static func lastTurnLimitMarker(in export: Data) -> String? {
        guard let current = try? JSONDecoder().decode(OpenCodeExportV2.self, from: export) else { return nil }
        let window = current.messages[(current.messages.lastIndex { $0.type == "user" }.map { $0 + 1 } ?? 0)...]
        for message in window {
            guard message.type == "idle" || message.type == "assistant" else { continue }
            guard let error = message.error, isLimit(error) else { continue }
            return message.id
        }
        return nil
    }

    /// True when the current turn ended in a provider limit.
    public static func hasLimit(in export: Data) -> Bool {
        lastTurnLimitMarker(in: export) != nil
    }

    private static func isLimit(_ error: OpenCodeExportV2.Failure) -> Bool {
        if error.status == 429 {
            return true
        }
        if let type = error.type?.lowercased(), type.contains("limit") || type.contains("quota") {
            return true
        }
        // The provider nests its own type inside the response body; parse it, never scan raw text.
        if let body = error.response?.body,
           let inner = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
           let nested = inner["error"] as? [String: Any],
           let type = (nested["type"] as? String)?.lowercased(),
           type.contains("limit") || type.contains("quota") {
            return true
        }
        return false
    }

    /// Runs both reads with the tile's own launch (executable, environment, folder). Blocking; call it
    /// off the main thread.
    public static func identity(
        executable: URL, environment: [String: String], directory: URL, since: Date, expected: String,
    ) -> OpenCodeSessionIdentity? {
        guard let list = list(executable: executable, environment: environment, directory: directory),
              let id = session(in: list, directory: directory.standardizedFileURL.path, since: since),
              let data = export(executable: executable, environment: environment, directory: directory, sessionID: id),
              let message = firstUserMessage(in: data, expected: expected) else { return nil }
        return OpenCodeSessionIdentity(sessionID: id, firstUserMessageID: message)
    }

    /// True once the named session exists in the tile's home and its first user message is `expected`:
    /// the proof that a session the Cockpit named up front (`OpenCodeSessionIdentifier`) runs this task.
    /// Blocking; call it off the main thread.
    public static func carries(
        executable: URL, environment: [String: String], directory: URL, sessionID: String, expected: String,
    ) -> Bool {
        guard let data = export(
            executable: executable, environment: environment, directory: directory, sessionID: sessionID,
        ) else { return false }
        return firstUserMessage(in: data, expected: expected) != nil
    }

    /// The start observation's reads (K2, F2): only through the tile's own running service, never with a
    /// fallback that boots a server on the account's shared database. Nil while it does not run. Blocking.
    public static func identityThroughRunningService(
        executable: URL, environment: [String: String], directory: URL, since: Date, expected: String,
    ) -> OpenCodeSessionIdentity? {
        OpenCodeServiceCommand.readThroughService(
            executable: executable, environment: environment, directory: directory, mayStartService: false,
        ) {
            guard let list = run(executable, listArguments, environment, directory),
                  let id = session(in: list, directory: directory.standardizedFileURL.path, since: since),
                  let data = exportThroughRunningService(
                      executable: executable, environment: environment, directory: directory, sessionID: id,
                  ),
                  let message = firstUserMessage(in: data, expected: expected) else { return nil }
            return OpenCodeSessionIdentity(sessionID: id, firstUserMessageID: message)
        }
    }

    /// The start observation's export, under the same rule. Blocking.
    public static func exportThroughRunningService(
        executable: URL, environment: [String: String], directory: URL, sessionID: String,
    ) -> Data? {
        guard !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sessionID.hasPrefix("-") else { return nil }
        return OpenCodeServiceCommand.readThroughService(
            executable: executable, environment: environment, directory: directory, mayStartService: false,
        ) { run(executable, ["session", "export", sessionID], environment, directory) }
    }

    private static let listArguments = ["session", "list", "--format", "json", "-n", "20"]

    static func list(executable: URL, environment: [String: String], directory: URL) -> Data? {
        // The worker's own managed service first: a private `--standalone` server would load a second
        // goal plugin instance that shares `goals.json` and can overwrite the session's goal state
        // (review 6, blocker 1; lab 1.11.2026).
        run(executable, listArguments, environment, directory)
            ?? run(
                executable,
                ["session", "list", "--standalone", "--format", "json", "-n", "20"],
                environment,
                directory,
            )
    }

    /// Reads one named session using its account's environment and folder. Blocking; call off the main
    /// thread. Returns native bytes on exit 0, else nil; consumers still validate the JSON and identity.
    public static func export(
        executable: URL, environment: [String: String], directory: URL, sessionID: String,
    ) -> Data? {
        // Never open the CLI's picker or interpret an option instead of a named session.
        guard !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sessionID.hasPrefix("-") else { return nil }
        return run(executable, ["session", "export", sessionID], environment, directory)
            ?? run(executable, ["session", "export", sessionID, "--standalone"], environment, directory)
            ?? run(executable, ["export", sessionID], environment, directory)
    }

    private static func run(
        _ executable: URL, _ arguments: [String], _ environment: [String: String], _ directory: URL,
    ) -> Data? {
        // OpenCode 1.19.3 can exit successfully after truncating piped JSON at 512 bytes. A regular
        // file preserves its complete output; mkstemp makes it private, unlink removes its name.
        var path = Array((FileManager.default.temporaryDirectory.path + "/opencode-lookup.XXXXXX").utf8CString)
        let descriptor = mkstemp(&path)
        guard descriptor >= 0 else { return nil }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? output.close()
            _ = unlink(path)
        }
        guard unlink(path) == 0 else { return nil }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0, (try? output.seek(toOffset: 0)) != nil else { return nil }
        return try? output.readToEnd()
    }
}

/// The part of `opencode export` the lookup reads.
private struct OpenCodeExport: Decodable {
    struct Info: Decodable {
        let id: String
        let role: String
    }

    struct Part: Decodable {
        let type: String
        let text: String?
    }

    struct Message: Decodable {
        let info: Info
        let parts: [Part]
    }

    let messages: [Message]
}

/// The part of `opencode session export` the lookup reads (2.x). An assistant message carries its
/// answer in `content` (`[{"type":"text","text":…}]`), not in a top-level `text`.
private struct OpenCodeExportV2: Decodable {
    struct Content: Decodable {
        let type: String
        let text: String?
    }

    struct Time: Decodable {
        let created: Double?
        let streamed: Double?
        let completed: Double?
    }

    struct Failure: Decodable {
        struct Response: Decodable {
            let body: String?
        }

        let type: String?
        let message: String?
        let status: Int?
        let response: Response?
    }

    struct Message: Decodable {
        let id: String
        let type: String
        let text: String?
        let content: [Content]?
        let time: Time?
        let finish: String?
        let rawFinish: String?
        let outcome: String?
        let error: Failure?

        /// The message's visible text, from either shape.
        var visibleText: String? {
            if let text, !text.isEmpty {
                return text
            }
            let joined = (content ?? []).filter { $0.type == "text" }.compactMap(\.text).joined()
            return joined.isEmpty ? nil : joined
        }
    }

    let messages: [Message]
}
