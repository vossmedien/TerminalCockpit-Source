import Foundation
import ProjectFeature
import SessionInsightFeature

/// `cockpit_history_search`: in which session something was discussed or decided, read from the
/// CLIs' own records (`SessionHistorySearch`), always within the caller's project as `cockpit_sessions`
/// resolves it. Unlike session metadata, snippets carry transcript text: a lead bound to its own repository
/// (ADR 0037) must not read other projects' records through this tool; searching every record stays with the
/// user's command palette.
extension DelegationMCPServer {
    /// The sources a test searches instead of the user's homes.
    @TaskLocal static var historySources: [SessionHistorySource]?

    func historySearchResult(_ arguments: [String: Any]) throws -> [String: Any] {
        guard let query = text(arguments["query"]) else { throw DelegationToolError.missing("query") }
        guard (arguments["scope"] as? String ?? "project") == "project" else {
            throw DelegationToolError.invalid("scope")
        }
        let entries = SessionInsightStore(inbox: inbox).read()?.sessions ?? []
        let project = try historyProject(arguments, entries: entries)
        let search = Self.historySources.map(SessionHistorySearch.init(sources:)) ?? .standard()
        let request = SessionHistoryRequest(
            query: query, scope: project.scope, cursor: text(arguments["cursor"]),
            limit: (arguments["limit"] as? NSNumber)?.intValue ?? 20, timeBudget: .seconds(2),
        )
        let page: SessionHistoryPage
        do {
            page = try search.page(request)
        } catch SessionHistoryError.invalidCursor {
            throw DelegationToolError.invalid("cursor")
        } catch {
            throw DelegationToolError.invalid("query")
        }
        var structured = Self.historyReply(page, entries: entries)
        structured["scope"] = "project"
        structured["project"] = project.name
        structured["folders"] = project.folders
        let data = try JSONSerialization.data(
            withJSONObject: structured,
            options: [.sortedKeys, .withoutEscapingSlashes],
        )
        var reply = MCPStdio.text(String(bytes: data, encoding: .utf8) ?? "")
        reply["structuredContent"] = structured
        return reply
    }

    /// The caller's project as `cockpit_sessions` resolves it: its sessions' folders and native IDs,
    /// plus the main checkout of the caller's folder (a worktree's records then include the
    /// repository's). Without a published project the named `cwd` alone is the scope, so an agent
    /// outside a tile can search its own folder. One Git call, for the caller's folder only.
    private func historyProject(
        _ arguments: [String: Any], entries: [SessionInsightEntry],
    ) throws -> (scope: SessionHistoryScope, name: String?, folders: [String]) {
        let hints = hints(arguments)
        let caller = SessionInsightCaller.resolve(hints, in: entries)
        // A bound tile or process searches its own project; a `cwd` it names cannot widen that to another
        // project's records (ADR 0037). A managed helper (tile or account set) whose caller is not resolved
        // exactly gets nothing: only an agent outside a tile names its folder.
        let managed = sessionID != nil || accountID != nil
        let exact = caller?.mayControl == true
        if managed, !exact {
            throw HistorySearchToolError.unknownProject
        }
        // An exact caller, also one found only through its tile's process among the ancestors, keeps its own
        // folder; only an unresolved, unmanaged agent scopes by the folder it names.
        let folder = exact ? caller?.entry.workingDirectory : hints.workingDirectory
        let projectID = SessionInsightScope.projectID(
            caller: caller, workingDirectory: folder,
            entries: entries, repository: { CheckoutStatusProbe.commonDirectory(of: $0) },
        )
        let members = projectID.map { id in entries.filter { $0.projectID == id } } ?? []
        let named = members.map(\.workingDirectory) + [folder].compactMap(\.self)
        guard !named.isEmpty else { throw HistorySearchToolError.unknownProject }
        let checkout = folder
            .flatMap { CheckoutStatusProbe.commonDirectory(of: $0, timeout: 2) }
            .flatMap { $0.hasSuffix("/.git") ? String($0.dropLast("/.git".count)) : nil }
        let folders = Array(Set(named + [checkout].compactMap(\.self))).sorted()
        return (
            SessionHistoryScope(folders: folders, nativeIDs: Set(members.compactMap(\.nativeThreadID))),
            members.first?.project, folders,
        )
    }

    /// Hits with the open Cockpit session that holds each native ID, and the completeness fields.
    private static func historyReply(_ page: SessionHistoryPage, entries: [SessionInsightEntry]) -> [String: Any] {
        let sessions = Dictionary(
            entries.compactMap { entry in entry.nativeThreadID.map { ($0.lowercased(), entry) } },
            uniquingKeysWith: { first, _ in first },
        )
        let hits = page.hits.map { hit -> [String: Any] in
            var row: [String: Any] = [
                "provider": hit.provider.rawValue, "role": hit.role.rawValue, "snippet": hit.snippet, "file": hit.file,
            ]
            row["nativeID"] = hit.nativeID
            row["date"] = hit.date?.ISO8601Format()
            row["workingDirectory"] = hit.workingDirectory
            if let entry = hit.nativeID.flatMap({ sessions[$0.lowercased()] }) {
                row["cockpitSession"] = [
                    "id": entry.id, "name": entry.name, "project": entry.project, "status": entry.status,
                ]
            }
            return row
        }
        var reply: [String: Any] = [
            "hits": hits, "truncated": page.truncated, "budgetExhausted": page.budgetExhausted,
            "inspectedFiles": page.inspectedFiles, "listedFiles": page.listedFiles,
            "skippedLines": page.skippedLines, "unreachableFiles": page.unreachableFiles,
        ]
        reply["nextCursor"] = page.nextCursor
        return reply
    }
}

enum HistorySearchToolError: LocalizedError {
    case unknownProject

    var errorDescription: String? {
        "Das Cockpit kann weder deine Session noch dein Projekt zuordnen. Gib „cwd“ (dein absolutes "
            + "Arbeitsverzeichnis) an."
    }
}

enum HistorySearchToolDefinitions {
    static let name = "cockpit_history_search"

    static var tool: [String: Any] {
        [
            "name": name,
            "description": """
            Volltextsuche, nur lesend, in den eigenen Verläufen der Claude- und Codex-Sessions (Nutzer- und \
            Antworttext, keine Toolausgaben): In welcher Session wurde X besprochen oder entschieden? Wörtlich, \
            ohne Groß-/Kleinschreibung, neueste Dateien zuerst; Treffer mit Ausschnitt, Datum und Session. \
            Bei truncated oder budgetExhausted mit nextCursor weiterlesen.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "minLength": 2, "maxLength": 200],
                    "scope": ["type": "string", "enum": ["project"], "description": "nur dein Projekt"],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 50, "description": "Standard 20"],
                    "cursor": ["type": "string", "description": "nextCursor der vorigen Seite"],
                    "cwd": ["type": "string", "description": "Dein absolutes Arbeitsverzeichnis"],
                ],
                "required": ["query"],
                "additionalProperties": false,
            ] as [String: Any],
        ]
    }
}
