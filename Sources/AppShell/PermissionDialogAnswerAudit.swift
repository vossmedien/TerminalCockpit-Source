import Foundation

/// One answer to a Claude permission dialog through `cockpit_session_answer`, taken or refused.
struct PermissionDialogAnswerAuditEntry: Codable, Equatable, Sendable {
    let at: Date
    /// `session:<tile>` (a lead), `orchestrator` or `agent:<external id>`; an unauthorized origin as it named itself.
    let responder: String
    /// The tile whose dialog was answered.
    let target: String
    /// The dialog's text as the Cockpit read it, one line.
    let dialog: String
    let dialogID: String?
    let option: Int
    /// The chosen option's label; nil when the dialog has no such option.
    let optionLabel: String?
    /// `applied` or the refusal's reason code.
    let outcome: String
    let requestID: String
}

/// The durable record of every answer to a permission dialog (docs/qa/permission-dialog-answer.md): one JSON
/// line per answer in a 0600 file; the receipt and, for an answer taken, the coordinator chat name it too.
enum PermissionDialogAnswerAudit {
    static var standardURL: URL {
        URL.applicationSupportDirectory.appending(path: "Terminal Cockpit/Audit/permission-dialog-answers.jsonl")
    }

    /// Tests write their own file.
    @TaskLocal static var fileURL: URL?

    /// Long enough for a whole command; a longer text ends in "…" so the cut is visible.
    static let textLimit = 2000

    /// What the hook asks to run, from the tool's full input: never the model-written `description` alone.
    /// Bash names its command, file tools their path and the start of the change; others every text field.
    static func permissionText(toolName: String, input: Data) -> String {
        let fields = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
        let text = { (key: String) in (fields[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let keys: [String] = switch toolName {
        case "Bash": ["command", "description"]
        case "Edit", "MultiEdit", "Write", "NotebookEdit":
            ["file_path", "notebook_path", "old_string", "new_string", "content", "new_source"]
        default: fields.keys.sorted()
        }
        var parts = keys.compactMap { key in text(key).map { "\(key)=\($0)" } }
        if toolName == "MultiEdit", let edits = fields["edits"] as? [[String: Any]] {
            parts += edits.compactMap { $0["new_string"] as? String }.map { "new_string=\($0)" }
        }
        return oneLine(toolName + ": " + (parts.isEmpty ? String(data: input, encoding: .utf8) ?? "" : parts
                .joined(separator: " · ")))
    }

    /// Appends on `PermissionDialogAnswerAuditStore`, never on the caller's (main) actor.
    static func append(_ entry: PermissionDialogAnswerAuditEntry, to url: URL? = nil) async throws {
        let file = url ?? fileURL ?? standardURL
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let line = try encoder.encode(entry) + Data("\n".utf8)
        try await PermissionDialogAnswerAuditStore.shared.append(line, to: file)
    }

    /// Every readable entry, oldest first; a damaged line is skipped, never the whole log.
    static func entries(at url: URL? = nil) -> [PermissionDialogAnswerAuditEntry] {
        guard let data = try? Data(contentsOf: url ?? fileURL ?? standardURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: UInt8(ascii: "\n")).compactMap {
            try? decoder.decode(PermissionDialogAnswerAuditEntry.self, from: Data($0))
        }
    }

    /// Values that look like credentials in a command: header, bearer, `NAME_TOKEN=…`, `--password …`, long keys.
    private static let secretPatterns: [(String, String)] = [
        (#"(?i)(authorization:\s*)(bearer\s+|basic\s+)?[^\s"']+"#, "$1$2***"),
        (#"(?i)(bearer\s+)[A-Za-z0-9._~+/=-]+"#, "$1***"),
        (
            #"(?i)\b([A-Z0-9_]*(TOKEN|SECRET|PASSWORD|PASSWD|API_?KEY|ACCESS_?KEY))=("[^"]*"|'[^']*'|\S+)"#,
            "$1=***",
        ),
        (#"(?i)(--?(token|password|secret|api-key|apikey)(=|\s+))\S+"#, "$1***"),
        (#"(?i)(x-[a-z-]*(key|token|secret)\s*:\s*)[^\s"']+"#, "$1***"),
        (#"(://[^/\s:@]+:)[^@\s/]+@"#, "$1***@"),
        (#"(\s-u\s+[^\s:]+:)\S+"#, "$1***"),
        (#"\b(?=[A-Za-z_]*[0-9])(?=[0-9_]*[A-Za-z])[A-Za-z0-9_]{32,}\b"#, "***"),
    ]

    static func redacted(_ text: String) -> String {
        secretPatterns.reduce(text) { value, rule in
            value.replacingOccurrences(of: rule.0, with: rule.1, options: .regularExpression)
        }
    }

    /// One line without control characters or credential values, cut to `textLimit`.
    static func oneLine(_ text: String) -> String {
        let flat = String(redacted(text).unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : Character($0)
        })
        let collapsed = flat.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return collapsed.count > textLimit ? String(collapsed.prefix(textLimit - 1)) + "…" : collapsed
    }
}
