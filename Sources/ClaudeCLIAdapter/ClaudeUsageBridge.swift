import Foundation
import Synchronization

/// Claude Code reports its subscription limits only to its status line. Sessions started by the
/// Cockpit get a small status line script that stores that input and then runs the user's own
/// status line unchanged, so the Cockpit can show Claude's remaining quota.
public enum ClaudeUsageBridge {
    public static let originalCommandVariable = "TERMINAL_COCKPIT_ORIGINAL_STATUSLINE"
    /// Names the account a status line belongs to, so every Claude account keeps its own quota.
    public static let accountVariable = "TERMINAL_COCKPIT_CLAUDE_ACCOUNT"
    /// Names the Cockpit tile, so the Cockpit learns which conversation it shows after `/resume`.
    public static let tileVariable = "TERMINAL_COCKPIT_TILE"

    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Terminal Cockpit/Claude", directoryHint: .isDirectory)
    }

    public static var snapshotURL: URL {
        directory.appending(path: "statusline.json")
    }

    public static func apiReadinessURL(forTile tile: UUID) -> URL {
        directory.appending(path: "api-console-\(tile.uuidString).json")
    }

    /// The API presentation process has no TUI status line. Its own fresh receipt carries no quota or credential.
    public static func apiConsoleIsReady(tile: UUID, conversation: UUID, process: Int32, startedAt: Date) -> Bool {
        let url = apiReadinessURL(forTile: tile)
        guard let data = try? Data(contentsOf: url),
              let capturedAt = (try? FileManager.default
                  .attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        else { return false }
        return apiConsoleIsReady(
            data: data,
            capturedAt: capturedAt,
            conversation: conversation,
            process: process,
            startedAt: startedAt,
        )
    }

    static func apiConsoleIsReady(
        data: Data,
        capturedAt: Date,
        conversation: UUID,
        process: Int32,
        startedAt: Date,
    ) -> Bool {
        guard capturedAt > startedAt,
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return value["session_id"] as? String == conversation.uuidString.lowercased()
            && value["pid"] as? Int == Int(process) && value["ready"] as? Bool == true
    }

    public static func apiConsoleInput(
        tile: UUID, conversation: UUID, process: Int32, startedAt: Date,
    ) -> ClaudeAPIInputReceipt? {
        let url = apiReadinessURL(forTile: tile)
        guard let data = try? Data(contentsOf: url),
              let capturedAt = (try? FileManager.default
                  .attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        else { return nil }
        return apiConsoleInput(
            data: data, capturedAt: capturedAt, conversation: conversation, process: process, startedAt: startedAt,
        )
    }

    static func apiConsoleInput(
        data: Data, capturedAt: Date, conversation: UUID, process: Int32, startedAt: Date,
    ) -> ClaudeAPIInputReceipt? {
        guard capturedAt > startedAt,
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              value["session_id"] as? String == conversation.uuidString.lowercased(),
              value["pid"] as? Int == Int(process),
              let ready = value["ready"] as? Bool,
              let instance = (value["instance_id"] as? String).flatMap(UUID.init(uuidString:))
        else { return nil }
        let accepted = value["accepted_input"] as? [String: String]
        let acceptedID = accepted?["id"].flatMap(UUID.init(uuidString:))
        let acceptedDigest = accepted?["digest"]
        guard accepted == nil || (acceptedID != nil && acceptedDigest?.count == 64) else { return nil }
        return .init(
            instanceID: instance, ready: ready, draftDigest: value["draft_digest"] as? String,
            submittedDigest: (value["submitted_input"] as? [String: String])?["digest"],
            acceptedID: acceptedID, acceptedDigest: acceptedDigest,
            question: ClaudeAPIQuestion.read(value["pending_question"]),
            questionReady: value["question_ready"] as? Bool == true,
            answeredQuestion: ClaudeAPIQuestionAcceptance.read(value["answered_question"]),
        )
    }

    static var scriptURL: URL {
        directory.appending(path: "statusline.sh")
    }

    /// The folder a Cockpit script writes into is its own, which the Cockpit names absolutely in the
    /// command it hands Claude. Never `$HOME`: a session may run with a home of its own, and a status
    /// line written there is one the Cockpit never sees (TC#67).
    static let scriptDirectory = #"dir="${0%/*}""#

    static let script = """
    #!/bin/bash
    input=$(cat)
    \(scriptDirectory)
    name="statusline-${\(accountVariable):-default}.json"
    printf '%s' "$input" > "$dir/.$name.tmp" && mv "$dir/.$name.tmp" "$dir/$name"
    if [ -n "$\(tileVariable)" ]; then
      tile="tile-$\(tileVariable).json"
      printf '%s' "$input" > "$dir/.$tile.tmp" && mv "$dir/.$tile.tmp" "$dir/$tile"
    fi
    if [ -n "$\(originalCommandVariable)" ]; then
      printf '%s' "$input" | bash -c "$\(originalCommandVariable)"
    fi
    """

    /// Writes the script and returns the `--settings` JSON plus the user's original status line
    /// command (from ~/.claude/settings.json) to hand through the environment.
    public static func prepare() throws -> (settings: String, originalCommand: String?) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(script.utf8).write(to: scriptURL, options: .atomic)
        let settings = try JSONSerialization.data(withJSONObject: [
            "statusLine": ["type": "command", "command": "bash \"\(scriptURL.path)\""],
            "hooks": ClaudeHookState.settings(),
        ] as [String: Any])
        return (String(bytes: settings, encoding: .utf8) ?? "{}", originalStatusLineCommand())
    }

    static func originalStatusLineCommand() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/settings.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let statusLine = object["statusLine"] as? [String: Any]
        else { return nil }
        return statusLine["command"] as? String
    }

    /// Snapshots per account id (the value of `accountVariable`), from every status line file.
    public static func readSnapshots() -> [String: ClaudeUsageSnapshot] {
        readSnapshots(in: directory)
    }

    /// A file unchanged since its last read is not decoded again (its date is the capture time).
    static let snapshotCache = ClaudeFileValueCache<ClaudeUsageSnapshot>()

    static func readSnapshots(in directory: URL) -> [String: ClaudeUsageSnapshot] {
        readSnapshotDirectory(in: directory)
    }

    private static let snapshotDirectoryCache = Mutex<
        [String: (modifiedAt: Date, size: Int, snapshot: ClaudeUsageSnapshot?)],
    >([:])

    /// The conversation each given tile's status line names. Only these tiles' files are read: the
    /// directory keeps files of closed tiles (1694: 521 files for 37 open tiles, read every few seconds).
    /// A file unchanged since its last read is not read again: the conversations are followed for every
    /// Claude tile, closed ones too (1718: 549 files read and parsed every pass, for ~85 running tiles).
    public static func currentSessionIDs(tiles: some Sequence<UUID>, in directory: URL = directory) -> [UUID: UUID] {
        var result: [UUID: UUID] = [:]
        for tile in tiles {
            let url = directory.appending(path: "tile-\(tile.uuidString).json")
            guard let status = ClaudeFileStatus(url) else {
                statusLines.withLock { $0[url.path] = nil }
                continue
            }
            if let known = statusLines.withLock({ $0[url.path] }), known.status == status {
                result[tile] = known.session
                continue
            }
            guard let data = try? Data(contentsOf: url) else { continue }
            let session = sessionID(inStatusLine: data)
            statusLines.withLock { $0[url.path] = (status, session) }
            result[tile] = session
        }
        return result
    }

    /// The conversation each status line file named when it had this identity, size and date.
    private static let statusLines = Mutex<[String: (status: ClaudeFileStatus, session: UUID?)]>([:])

    /// Forgets what a tile's Claude last reported, so only a newly started process can report ready.
    public static func clearStatusLine(forTile tile: UUID) {
        try? FileManager.default.removeItem(at: directory.appending(path: "tile-\(tile.uuidString).json"))
    }

    /// Tiles whose status line was drawn after their current process started: a file left by an
    /// earlier process of the same conversation (a resume, an app restart) does not mean ready.
    public static func currentSessionIDs(drawnAfter processStarts: [UUID: Date]) -> [UUID: UUID] {
        let sessions = currentSessionIDs(tiles: processStarts.keys)
        return drawn(sessions, after: processStarts) { tile in
            let path = directory.appending(path: "tile-\(tile.uuidString).json").path
            return statusLines.withLock { $0[path]?.status.modifiedAt } ?? statusLineDate(forTile: tile)
        }
    }

    static func drawn(
        _ sessions: [UUID: UUID], after processStarts: [UUID: Date], at drawnAt: (UUID) -> Date?,
    ) -> [UUID: UUID] {
        sessions.filter { tile, _ in
            guard let start = processStarts[tile], let drawn = drawnAt(tile) else { return false }
            return drawn > start
        }
    }

    /// When the status line of a tile was last drawn: Claude draws it once its input is ready.
    public static func statusLineDate(forTile tile: UUID) -> Date? {
        let url = directory.appending(path: "tile-\(tile.uuidString).json")
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    static func sessionID(inStatusLine data: Data) -> UUID? {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (object?["session_id"] as? String).flatMap(UUID.init(uuidString:))
    }

    public static func readSnapshot(from url: URL = snapshotURL) -> ClaudeUsageSnapshot? {
        guard let data = try? Data(contentsOf: url),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        else { return nil }
        return ClaudeUsageSnapshot(json: data, capturedAt: attributes[.modificationDate] as? Date ?? Date())
    }
}

private extension ClaudeUsageBridge {
    static func readSnapshotDirectory(in directory: URL) -> [String: ClaudeUsageSnapshot] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .fileResourceIdentifierKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys,
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles],
        )) ?? []
        var result: [String: ClaudeUsageSnapshot] = [:]
        for url in urls {
            let file = url.lastPathComponent
            guard file.hasPrefix("statusline-"), file.hasSuffix(".json") else { continue }
            let account = String(file.dropFirst("statusline-".count).dropLast(".json".count))
            if let snapshot = cachedDirectorySnapshot(url: url, keys: Set(keys)) {
                result[account] = snapshot
            }
        }
        return result
    }

    static func cachedDirectorySnapshot(url: URL, keys: Set<URLResourceKey>) -> ClaudeUsageSnapshot? {
        if let values = try? url.resourceValues(forKeys: keys),
           let modifiedAt = values.contentModificationDate {
            let size = values.fileSize ?? 0
            if let cached = snapshotDirectoryCache.withLock({ $0[url.path] }),
               cached.modifiedAt == modifiedAt, cached.size == size {
                return cached.snapshot
            }
            let snapshot = (try? Data(contentsOf: url)).flatMap {
                ClaudeUsageSnapshot(json: $0, capturedAt: modifiedAt)
            }
            snapshotDirectoryCache.withLock {
                $0[url.path] = (modifiedAt: modifiedAt, size: size, snapshot: snapshot)
            }
            return snapshot
        }
        return snapshotCache.value(at: url) { status in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return ClaudeUsageSnapshot(json: data, capturedAt: status.modifiedAt)
        }
    }
}
