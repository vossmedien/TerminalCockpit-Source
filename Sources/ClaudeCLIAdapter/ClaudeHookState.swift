import Foundation

/// What Claude Code itself reported about a Cockpit tile through its hooks: the last lifecycle
/// event and, for notifications, their type. The hook keeps no content (no prompt, message or
/// path), only the event name, so the file says what Claude does, never what it says. Of a submitted
/// prompt it keeps only a digest (`ClaudePromptAcknowledgement`).
public struct ClaudeHookState: Equatable, Sendable {
    public enum Activity: String, Equatable, Sendable {
        /// Between a prompt and the end of the turn.
        case working
        /// Claude asks for a permission or a choice in the terminal.
        case blocked
        /// The turn ended; Claude waits for the next prompt.
        case idle
    }

    public let event: String
    public let notification: String?
    /// `SessionStart`'s `source` (startup, resume, clear, compact, fork) or `PreCompact`'s `trigger`
    /// (manual, auto); nil for other events and in files written before.
    public let source: String?
    public let reportedAt: Date
    /// The script that wrote this report also writes `ClaudePromptAcknowledgement`s; false in files of
    /// an earlier script or where its tools are missing.
    public let acknowledgesPrompts: Bool
    /// The installed hook script's revision. Files of scripts before the permission channel report 0
    /// and are never treated as approval-capable.
    public let revision: Int

    public init(
        event: String, notification: String?, source: String? = nil, reportedAt: Date,
        acknowledgesPrompts: Bool = false, revision: Int = 0,
    ) {
        self.event = event
        self.notification = notification
        self.source = source
        self.reportedAt = reportedAt
        self.acknowledgesPrompts = acknowledgesPrompts
        self.revision = revision
    }

    /// A permission dialog waits briefly for the app's answer; its hook outlives that wait.
    static let permissionHookTimeout = 60
    static let permissionWaitSeconds = 45
    /// Claude's AskUserQuestion waits for the user up to an hour under its own handler (TC#267 probe
    /// 04.12.2026: 3600 s carried; past it Claude ends the hook with SIGTERM). The script gives up 30 s before,
    /// printing nothing, so Claude's own dialog stays open and answerable in the tile.
    static let questionHookTimeout = 3600
    static let questionWaitSeconds = 3570

    /// The events the hook listens to; tool events mark the turn as still running. `PreCompact` and
    /// `SessionStart` with source `compact` frame a compaction (hooks reference, checked 19.10.2026).
    /// `Elicitation` is an MCP server's input dialog, which has no permission hook; `ElicitationResult`
    /// follows the user's answer (both in Claude Code 2.1.323, 13.11.2026). The script prints nothing
    /// for them, so Claude shows its own dialog and sends the user's answer unchanged.
    public static let events = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop", "StopFailure",
        "PreCompact", "PermissionRequest", "Elicitation", "ElicitationResult",
    ]

    /// Claude announced a compaction that has not yet restarted the conversation.
    public var isCompacting: Bool {
        event == "PreCompact"
    }

    /// The conversation continues from a compacted transcript.
    public var isAfterCompaction: Bool {
        event == "SessionStart" && source == "compact"
    }

    public var activity: Activity? {
        switch event {
        case "UserPromptSubmit", "PreToolUse", "PostToolUse", "PreCompact", "ElicitationResult": .working
        // An automatic compaction runs inside a turn; afterwards the transcript decides.
        case "SessionStart": isAfterCompaction ? nil : .idle
        case "Stop", "StopFailure": .idle
        case "PermissionRequest", "Elicitation": .blocked
        case "Notification": notification == "permission_prompt" ? .blocked : notification == "idle_prompt" ? .idle :
            nil
        default: nil
        }
    }

    static let script = """
    #!/bin/bash
    # cockpit-hook-revision: \(ClaudePermissionRequest.hookRevision)
    input=$(cat)
    [ -n "$\(ClaudeUsageBridge.tileVariable)" ] || exit 0
    \(ClaudeUsageBridge.scriptDirectory)
    value() {
      printf '%s' "$input" | grep -o '"'"$1"'" *: *"[A-Za-z_]*"' | head -n 1 | sed 's/.*"\\([A-Za-z_]*\\)"$/\\1/'
    }
    event=$(value hook_event_name)
    \(ClaudePermissionRequest.workerDenyFragment)
    kind=$(value notification_type)
    source=""
    case "$event" in
      SessionStart) source=$(value source) ;;
      PreCompact) source=$(value trigger) ;;
    esac
    acks=""
    command -v plutil >/dev/null && command -v shasum >/dev/null && acks="1"
    file="hook-$\(ClaudeUsageBridge.tileVariable).json"
    printf '{"event":"%s","notification":"%s","source":"%s","acks":"%s","revision":"\(ClaudePermissionRequest
        .hookRevision)"}' \
      "$event" "$kind" "$source" "$acks" \\
      > "$dir/.$file.tmp"
    mv "$dir/.$file.tmp" "$dir/$file"
    \(ClaudeWorkerRemovalGuard.hookFragment)
    if [ "$event" = "PermissionRequest" ]; then
      id=$(uuidgen | tr 'A-Z' 'a-z')
      req="$dir/\(ClaudePermissionRequest.filePrefix)${\(ClaudeUsageBridge.tileVariable)}__$id.json"
      resp="$dir/\(ClaudePermissionRequest.filePrefix)${\(ClaudeUsageBridge.tileVariable)}__$id-response.json"
      tool=$(printf '%s' "$input" | plutil -extract tool_name raw -o - - 2>/dev/null)
      wait="${TERMINAL_COCKPIT_PERMISSION_WAIT_SECONDS:-\(permissionWaitSeconds)}" fallback=\(permissionWaitSeconds)
      if [ "$tool" = "AskUserQuestion" ]; then
        # Only the question handler (argument `question`, its own timeout) waits on a question: one request.
        [ "${1:-}" = "question" ] || exit 0
        wait="${TERMINAL_COCKPIT_QUESTION_WAIT_SECONDS:-\(questionWaitSeconds)}" fallback=\(questionWaitSeconds)
      fi
      case "$wait" in ''|*[!0-9]*) wait=$fallback ;; esac
      # Esc in the tile ends the hook with SIGTERM: its request goes with it.
      trap 'rm -f "$req"; exit 0' TERM INT HUP
      (umask 077; printf '%s' "$input" > "$req")
      i=0
      while [ "$i" -lt "$((wait * 5))" ]; do
        if [ -f "$resp" ]; then
          plutil -extract output json -o - "$resp" 2>/dev/null
          rm -f "$resp" "$req"
          exit 0
        fi
        # The app withdrew the request: its call was answered in the tile.
        [ -f "$req" ] || exit 0
        sleep 0.2
        i=$((i + 1))
        # The app reads requests of the last five minutes; a long wait keeps its file fresh.
        if [ $((i % 300)) -eq 0 ]; then touch "$req"; fi
      done
      rm -f "$req"
      exit 0
    fi
    if [ "$event" = "UserPromptSubmit" ] && [ -n "$acks" ] \\
      && text=$(printf '%s' "$input" | plutil -extract prompt raw -o - - 2>/dev/null); then
      digest=$(printf '%s' "$text" | sed -E 's#</?pasted_content id="[^"]*">##g' | LC_ALL=C tr -d ' \\t\\n\\r\\v\\f' \\
        | shasum -a 256 | cut -c1-64)
      prompt=$(printf '%s' "$input" | plutil -extract prompt_id raw -o - - 2>/dev/null | tr -cd 'A-Za-z0-9-')
      log="$dir/\(ClaudePromptAcknowledgement.filePrefix)$\(ClaudeUsageBridge.tileVariable).log"
      printf '%s %s %s\\n' "$(date +%s)" "$digest" "$prompt" >> "$log"
      if [ "$(stat -f %z "$log")" -gt \(ClaudePromptAcknowledgement.maximumBytes) ]; then
        tail -n \(ClaudePromptAcknowledgement.keptLines) "$log" > "$log.tmp" && mv "$log.tmp" "$log"
      fi
    fi
    if [ "$event" = "SessionStart" ] && [ "$source" = "compact" ]; then
      state="$dir/\(ClaudeCompactionContext.filePrefix)$\(ClaudeUsageBridge.tileVariable).md"
      if [ -f "$state" ]; then
        age=$(( $(date +%s) - $(stat -f %m "$state") ))
        [ "$age" -ge 0 ] && [ "$age" -lt \(ClaudeCompactionContext.maximumAge) ] && cat "$state"
      fi
    fi
    if [ "$event" = "SessionStart" ] && [ "$source" = "resume" ]; then
      wake="$dir/\(ClaudeCompactionContext.wakeFilePrefix)$\(ClaudeUsageBridge.tileVariable).md"
      if [ -f "$wake" ]; then
        age=$(( $(date +%s) - $(stat -f %m "$wake") ))
        [ "$age" -ge 0 ] && [ "$age" -lt \(ClaudeCompactionContext.maximumAge) ] && cat "$wake"
        rm -f "$wake"
      fi
    fi
    exit 0
    """

    /// The `hooks` part of the Cockpit's `--settings`: every event runs the same small script,
    /// written into `directory` (the Cockpit's Claude folder; tests pass their own).
    static func settings(directory: URL = ClaudeUsageBridge.directory) throws -> [String: Any] {
        let scriptURL = directory.appending(path: "hook.sh"), data = Data(script.utf8)
        // Written only when it changes, so its date says since when every tile runs this script.
        if (try? Data(contentsOf: scriptURL)) != data {
            try data.write(to: scriptURL, options: .atomic)
        }
        let command: [String: Any] = ["type": "command", "command": "bash \"\(scriptURL.path)\"", "timeout": 5]
        let handler: [String: Any] = ["hooks": [command]]
        var result = Dictionary(uniqueKeysWithValues: events.map { ($0, [handler]) })
        // The permission dialog waits for the app's answer. Its hook must outlive that wait; a
        // timeout leaves the terminal dialog in place because the script prints nothing. The handler
        // without matcher hears AskUserQuestion too and leaves it to the question handler (`question`).
        let permissionHandler: [String: Any] = [
            "hooks": [
                [
                    "type": "command", "command": "bash \"\(scriptURL.path)\"",
                    "timeout": permissionHookTimeout,
                ],
            ],
        ]
        let questionHandler: [String: Any] = [
            "matcher": "AskUserQuestion",
            "hooks": [
                [
                    "type": "command", "command": "bash \"\(scriptURL.path)\" question",
                    "timeout": questionHookTimeout,
                ],
            ],
        ]
        result["PermissionRequest"] = [permissionHandler, questionHandler]
        // Beside the state report: Bash commands that kill by name or pattern are refused (TC#126).
        // `hook.sh` itself runs the worker's removal guard, so it adds no hook command of its own.
        try ClaudeWorkerRemovalGuard.install(directory: directory)
        try result["PreToolUse", default: []].append(ClaudeKillGuardHook.handler(directory: directory))
        return result
    }

    public static func fileURL(forTile tile: UUID, directory: URL = ClaudeUsageBridge.directory) -> URL {
        directory.appending(path: "hook-\(tile.uuidString).json")
    }

    /// Since when the tiles' hooks run the current script; nil before a tile was started with it.
    public static func scriptDate(directory: URL = ClaudeUsageBridge.directory) -> Date? {
        let path = directory.appending(path: "hook.sh").path
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// The last report of a tile's Claude, if it reported since `since`.
    public static func read(tile: UUID, since: Date? = nil, directory: URL = ClaudeUsageBridge.directory) -> Self? {
        let url = fileURL(forTile: tile, directory: directory)
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let event = object["event"], !event.isEmpty,
              let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        else { return nil }
        if let since, date < since {
            return nil
        }
        let notification = object["notification"].flatMap { $0.isEmpty ? nil : $0 }
        let source = object["source"].flatMap { $0.isEmpty ? nil : $0 }
        return Self(
            event: event, notification: notification, source: source, reportedAt: date,
            acknowledgesPrompts: object["acks"] == "1", revision: object["revision"].flatMap(Int.init) ?? 0,
        )
    }
}

/// The hook gets no `tool_use_id` (TC#267 probe 04.12.2026, point 4): the session's transcript names the call.
public extension ClaudePermissionRequest {
    enum TranscriptStanding: Equatable, Sendable {
        /// The last call of this tool with these questions, still without its `tool_result`.
        case open(toolUseID: String)
        /// That call has its `tool_result` (a key in the tile, Esc): a hook answer now is dropped unseen.
        case answered(toolUseID: String)
        /// No transcript of this request's session, or no such call in its last `maximumBytes`.
        case unknown
    }

    /// Where this question stands in its session's transcript: `transcript_path` must be the file of the
    /// hook's `session_id`; the last call of the same tool with the same questions is this request's.
    func transcriptStanding(maximumBytes: Int = 1 << 20) -> TranscriptStanding {
        let expected = Self.questions(Self.object(toolInput))
        guard !expected.isEmpty, let sessionID, !sessionID.isEmpty, let transcriptPath,
              URL(fileURLWithPath: transcriptPath).lastPathComponent == sessionID + ".jsonl",
              let tail = Self.tail(of: URL(fileURLWithPath: transcriptPath), maximumBytes: maximumBytes)
        else { return .unknown }
        var call: String?, results: Set<String> = []
        let marker = Data(#""tool_"#.utf8)
        for line in tail.split(separator: UInt8(ascii: "\n")) where line.range(of: marker) != nil {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let content = (record["message"] as? [String: Any])?["content"] as? [[String: Any]]
            else { continue }
            for item in content {
                if item["type"] as? String == "tool_use", item["name"] as? String == toolName,
                   let id = item["id"] as? String,
                   Self.questions(item["input"] as? [String: Any] ?? [:]) == expected {
                    call = id
                } else if item["type"] as? String == "tool_result", let id = item["tool_use_id"] as? String {
                    results.insert(id)
                }
            }
        }
        guard let call else { return .unknown }
        return results.contains(call) ? .answered(toolUseID: call) : .open(toolUseID: call)
    }

    private static func object(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// The file's last `maximumBytes`, from the first whole line on.
    private static func tail(of url: URL, maximumBytes: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(maximumBytes) ? size - UInt64(maximumBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        guard start > 0 else { return data }
        return data.firstIndex(of: UInt8(ascii: "\n")).map { Data(data[data.index(after: $0)...]) }
    }
}
