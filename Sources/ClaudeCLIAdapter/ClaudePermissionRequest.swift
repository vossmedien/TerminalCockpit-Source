import Foundation

/// One open Claude Code `PermissionRequest` as its hook left it: the request waits in a 0600 file
/// until the app writes the decision beside it. The hook prints nothing on timeout, so Claude's own
/// dialog stays in place. No prompt, tool input or answer travels through argv.
public struct ClaudePermissionRequest: Equatable, Sendable {
    public struct Question: Equatable, Sendable {
        public let header: String?
        public let question: String
        public let options: [String]
        public let multiSelect: Bool

        public init(header: String?, question: String, options: [String], multiSelect: Bool) {
            self.header = header
            self.question = question
            self.options = options
            self.multiSelect = multiSelect
        }
    }

    public enum Decision: String, Equatable, Sendable {
        case allow
        case deny
    }

    public let requestID: String
    public let toolName: String
    /// One safe display line, never written to the journal.
    public let summary: String
    public let questions: [Question]
    public let plan: String?
    /// The hook's original `tool_input`; answers echo it and add `answers`, plan approval reuses it.
    public let toolInput: Data
    public let fileURL: URL
    /// The hook's `session_id` and `transcript_path`: the hook gets no `tool_use_id`, so these tie a question
    /// to its call in the transcript (`transcriptStanding`). Nil from a request without them.
    public let sessionID: String?
    public let transcriptPath: String?

    public var isQuestion: Bool {
        toolName == "AskUserQuestion" || !questions.isEmpty
    }

    public var isPlan: Bool {
        toolName == "ExitPlanMode" || plan != nil
    }

    public init(
        requestID: String, toolName: String, summary: String, questions: [Question], plan: String?,
        toolInput: Data, fileURL: URL, sessionID: String? = nil, transcriptPath: String? = nil,
    ) {
        self.requestID = requestID
        self.toolName = toolName
        self.summary = summary
        self.questions = questions
        self.plan = plan
        self.toolInput = toolInput
        self.fileURL = fileURL
        self.sessionID = sessionID
        self.transcriptPath = transcriptPath
    }
}

public extension ClaudePermissionRequest {
    /// The hook revision that registers `PermissionRequest`. Older scripts only wrote lifecycle
    /// events, so their tiles never leave a request and the app offers no approval.
    static let hookRevision = 2
    static let filePrefix = "permission-v2-"
    static let journalPrefix = "permission-journal-"

    static func requestFileURL(tile: UUID, requestID: String, directory: URL = ClaudeUsageBridge.directory)
        -> URL {
        directory.appending(path: "\(filePrefix)\(tile.uuidString)__\(requestID).json")
    }

    static func responseFileURL(tile: UUID, requestID: String, directory: URL = ClaudeUsageBridge.directory)
        -> URL {
        directory.appending(path: "\(filePrefix)\(tile.uuidString)__\(requestID)-response.json")
    }

    static func journalURL(tile: UUID, directory: URL = ClaudeUsageBridge.directory) -> URL {
        directory.appending(path: "\(journalPrefix)\(tile.uuidString).log")
    }

    static func parse(_ data: Data, fileURL: URL = URL(fileURLWithPath: "/")) -> Self? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let toolName = object["tool_name"] as? String, !toolName.isEmpty,
              let toolInput = object["tool_input"],
              let inputData = try? JSONSerialization.data(withJSONObject: toolInput),
              let requestID = Self.requestID(fromFileName: fileURL.lastPathComponent),
              UUID(uuidString: requestID) != nil
        else { return nil }
        let input = toolInput as? [String: Any] ?? [:]
        let questions = Self.questions(input)
        let plan = input["plan"] as? String
        return Self(
            requestID: requestID, toolName: toolName, summary: Self.summary(
                toolName: toolName,
                input: input,
                plan: plan,
            ),
            questions: questions, plan: plan, toolInput: inputData, fileURL: fileURL,
            sessionID: object["session_id"] as? String, transcriptPath: object["transcript_path"] as? String,
        )
    }

    /// Writes the hook's answer atomically. `updatedInput` is the complete replacement object.
    static func writeResponse(
        tile: UUID, requestID: String, decision: Decision, updatedInput: [String: Any]? = nil,
        message: String? = nil, directory: URL = ClaudeUsageBridge.directory,
    ) throws {
        var behavior: [String: Any] = ["behavior": decision.rawValue]
        if let updatedInput, decision == .allow {
            behavior["updatedInput"] = updatedInput
        }
        if let message, decision == .deny {
            behavior["message"] = message
        }
        let output: [String: Any] = [
            "hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": behavior],
        ]
        let response: [String: Any] = ["request_id": requestID, "output": output]
        let data = try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
        let url = responseFileURL(tile: tile, requestID: requestID, directory: directory)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Removes an answered request; the hook only waits for the response file.
    static func removeRequest(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// The complete `updatedInput` for a question answer. Every question must have an answer; the
    /// original questions array is echoed unchanged, as Claude requires.
    func answeredInput(_ answers: [String: String]) -> [String: Any]? {
        guard !questions.isEmpty, questions.allSatisfy({ !(answers[$0.question] ?? "").isEmpty }) else {
            return nil
        }
        var input = (try? JSONSerialization.jsonObject(with: toolInput)) as? [String: Any] ?? [:]
        input["questions"] = Self.originalQuestions(toolInput) ?? []
        input["answers"] = answers
        return input
    }

    /// The original `tool_input` for a plan approval; it replaces the input unchanged.
    var planInput: [String: Any]? {
        guard isPlan else { return nil }
        return (try? JSONSerialization.jsonObject(with: toolInput)) as? [String: Any]
    }

    static func appendJournal(
        tile: UUID, request: Self, decision: Decision, at date: Date = Date(),
        directory: URL = ClaudeUsageBridge.directory,
    ) {
        let line = [
            String(Int(date.timeIntervalSince1970)), request.requestID, request.toolName, decision.rawValue,
        ].joined(separator: " ") + "\n"
        let url = journalURL(tile: tile, directory: directory)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private static func requestID(fromFileName name: String) -> String? {
        guard let separator = name.range(of: "__"), name.hasSuffix(".json") else { return nil }
        let tail = name[separator.upperBound...].dropLast(".json".count)
        guard !tail.contains("-response") else { return nil }
        return String(tail)
    }

    internal static func questions(_ input: [String: Any]) -> [Question] {
        (input["questions"] as? [[String: Any]] ?? []).compactMap { value in
            guard let question = value["question"] as? String, !question.isEmpty else { return nil }
            let options = (value["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
            return Question(
                header: (value["header"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                question: question, options: options, multiSelect: value["multiSelect"] as? Bool ?? false,
            )
        }
    }

    private static func originalQuestions(_ data: Data) -> [[String: Any]]? {
        guard let input = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return input["questions"] as? [[String: Any]]
    }

    private static func summary(toolName: String, input: [String: Any], plan: String?) -> String {
        if toolName == "AskUserQuestion" {
            return questions(input).first?.question ?? "Rückfrage"
        }
        if toolName == "ExitPlanMode" {
            return plan?.split(separator: "\n").first.map(String.init) ?? "Plan"
        }
        for key in ["description", "command", "file_path", "path", "url", "pattern"] {
            if let value = input[key] as? String, !value.isEmpty {
                return String(value.prefix(160))
            }
        }
        return toolName
    }
}

/// A worker tile never waits for a person (follow-up B to 9c53a58f, `docs/qa/worker-permission-deny.md`).
extension ClaudePermissionRequest {
    /// The tools a worker's dialog still reaches the app with: a question or a plan is a step of the task,
    /// not a permission (follow-up B to 9c53a58f).
    static let workerAnsweredTools = ["AskUserQuestion", "ExitPlanMode"]
    static let workerDenyReason = "worker-bypass"

    /// What a worker under `bypassPermissions` reads instead of a dialog nobody answers. No `'` or `"`: the
    /// hook prints it single-quoted.
    static let workerDenyMessage = """
    Terminal Cockpit: Worker-Kacheln bekommen keine Einzelfreigaben, niemand beantwortet diesen Dialog; \
    der Schritt lief nicht. Es ist eine eingebaute Sicherheitsprüfung, die auch der Bypass-Modus nicht \
    aufhebt. Formuliere den Schritt so, dass er ohne Freigabe läuft: literale absolute Pfade in deinem \
    Worktree oder Scratchpad statt Variablen, $(…) oder Globs; keine verschachtelte Parameter- oder \
    Array-Expansion (zsh ${(@f)…}, ${F[@]}) und keine Befehlssubstitution in Argumentlisten, sondern die \
    Pfade ausgeschrieben; Prozesse beendest du per konkreter PID, nicht über $! in Variablen; einfache \
    Einzelbefehle statt zusammengesetzter Inline-Shells (sh -c, ssh host „…“, eval, Hintergrund-&); ein \
    Skript im eigenen Worktree nur für \
    einen Schritt, der selbst erlaubt ist. Umgehe die Prüfung nicht (nicht aufteilen, nicht in ein Skript \
    oder anderes Werkzeug auslagern, um sie zu umgehen). Geht es nicht ohne Freigabe, lass den Schritt weg \
    und melde ihn deinem Lead per cockpit_note (Befehl, Zweck).
    """

    /// The worker's whole deny answer. It lies beside `hook.sh` as `workerDenyFileName`, so `hook.sh` itself
    /// never names a `message` field (it reads none from a payload, `ClaudeActivityResolutionTests`).
    static var workerDenyOutput: String {
        hookJSON([
            "hookSpecificOutput": [
                "hookEventName": "PermissionRequest",
                "decision": ["behavior": Decision.deny.rawValue, "message": workerDenyMessage],
            ],
        ])
    }

    static let workerDenyFileName = "worker-deny.json"

    /// `hook.sh`'s part for `PermissionRequest`, before it reports the state or leaves a request file:
    /// a tile the launch marked as worker answers every tool but `workerAnsweredTools` at once with `deny`
    /// while Claude runs in `bypassPermissions`, and journals it. Leads run `dontAsk`, free tiles carry no
    /// mark; for them the request goes on to the app unchanged. Without the answer file it stays silent.
    static var workerDenyFragment: String {
        let role = ClaudeWorkerRemovalGuard.roleVariable, worker = ClaudeWorkerRemovalGuard.workerRole
        return """
        if [ "$event" = "PermissionRequest" ] && [ "${\(role):-}" = "\(worker)" ] && command -v plutil >/dev/null \\
          && [ -f "$dir/\(workerDenyFileName)" ]; then
          mode=$(printf '%s' "$input" | plutil -extract permission_mode raw -o - - 2>/dev/null)
          tool=$(printf '%s' "$input" | plutil -extract tool_name raw -o - - 2>/dev/null | tr -cd 'A-Za-z0-9_.:-')
          if [ "$mode" = "bypassPermissions" ]; then
            case "$tool" in
              \(workerAnsweredTools.joined(separator: "|"))) ;;
              *)
                cat "$dir/\(workerDenyFileName)"
                (umask 077; printf '%s %s %s deny \(workerDenyReason)\\n' "$(date +%s)" "$(uuidgen | tr 'A-Z' 'a-z')" \\
                  "${tool:-unknown}" >> "$dir/\(journalPrefix)$\(ClaudeUsageBridge.tileVariable).log")
                exit 0 ;;
            esac
          fi
        fi
        """
    }

    /// The lead's read rule for every tile's permission journal, and only for those: `dontAsk` denied
    /// `tail` on it outside the lead's folder even with `Bash(tail *)` approved (lab 21.11.2026).
    public static func journalReadRule(directory: URL = ClaudeUsageBridge.directory) -> String {
        "Read(/\(directory.path)/\(journalPrefix)*.log)"
    }

    /// One line of hook JSON with sorted keys and unescaped slashes.
    static func hookJSON(_ object: [String: Any]) -> String {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        let data = try? JSONSerialization.data(withJSONObject: object, options: options)
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}
