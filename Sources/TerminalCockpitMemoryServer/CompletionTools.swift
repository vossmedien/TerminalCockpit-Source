import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature
import SQLitePersistenceAdapter

/// `cockpit_completions`: recorded worker completions, read-only, newest report first. Privacy as in
/// `cockpit_history_search`: a session (tile or account helper) reads only its own project, resolved
/// exactly as `cockpit_sessions` does; a `cwd` cannot widen that. An agent outside the Cockpit is scoped
/// like the other read tools: its folder's project, or `scope: all` and a `project` filter.
extension DelegationMCPServer {
    /// The database a test reads instead of the app's.
    @TaskLocal static var completionDatabase: URL?

    func completionsResult(_ arguments: [String: Any]) throws -> [String: Any] {
        let reader = SQLiteCompletionReader(databaseURL: Self.completionDatabase ?? inbox.directory
            .deletingLastPathComponent().appending(path: "cockpit.sqlite"))
        let scope = try completionScope(arguments, reader: reader)
        var query = WorkerCompletionQuery(
            projectIDs: scope.projectID.map { [$0] }, cursor: text(arguments["cursor"]),
            limit: min(max((arguments["limit"] as? NSNumber)?.intValue ?? 20, 1), 50),
        )
        if let result = text(arguments["result"]) {
            guard let parsed = WorkerCompletionRecord.Result(rawValue: result) else {
                throw DelegationToolError.invalid("result")
            }
            query.results = [parsed]
        }
        query.since = try completionDate(arguments, "since")
        query.until = try completionDate(arguments, "until")
        let page: WorkerCompletionPage
        do {
            page = try reader.page(query)
        } catch WorkerCompletionQueryError.invalidCursor {
            throw DelegationToolError.invalid("cursor")
        }
        var structured: [String: Any] = [
            "scope": scope.projectID == nil ? "all" : "project", "completions": page.records.map(Self.completionRow),
        ]
        structured["project"] = scope.name
        structured["nextCursor"] = page.nextCursor
        let data = try JSONSerialization.data(
            withJSONObject: structured, options: [.sortedKeys, .withoutEscapingSlashes],
        )
        var reply = MCPStdio.text(String(bytes: data, encoding: .utf8) ?? "")
        reply["structuredContent"] = structured
        return reply
    }

    /// nil project: every project (only an agent outside the Cockpit, explicitly).
    private func completionScope(
        _ arguments: [String: Any], reader: SQLiteCompletionReader,
    ) throws -> (projectID: ProjectID?, name: String?) {
        let entries = SessionInsightStore(inbox: inbox).read()?.sessions ?? []
        let hints = hints(arguments)
        let caller = SessionInsightCaller.resolve(hints, in: entries)
        let managed = sessionID != nil || accountID != nil
        let wantsAll = (arguments["scope"] as? String) == "all"
        if managed {
            guard caller?.mayControl == true, !wantsAll, text(arguments["project"]) == nil,
                  let own = caller.flatMap({ UUID(uuidString: $0.entry.projectID) })
            else { throw CompletionToolError.ownProjectOnly }
            return (ProjectID(rawValue: own), caller?.entry.project)
        }
        if let named = text(arguments["project"]) {
            guard let project = try reader.projects().first(where: {
                $0.name.caseInsensitiveCompare(named) == .orderedSame
                    || $0.projectID.rawValue.uuidString.caseInsensitiveCompare(named) == .orderedSame
            }) else { throw DelegationToolError.invalid("project") }
            return (project.projectID, project.name)
        }
        if wantsAll {
            return (nil, nil)
        }
        guard let id = SessionInsightScope.projectID(
            caller: caller, workingDirectory: hints.workingDirectory, entries: entries,
            repository: { CheckoutStatusProbe.commonDirectory(of: $0) },
        ), let uuid = UUID(uuidString: id) else { throw CompletionToolError.unknownProject }
        return (ProjectID(rawValue: uuid), entries.first { $0.projectID == id }?.project)
    }

    private func completionDate(_ arguments: [String: Any], _ key: String) throws -> Date? {
        guard let value = text(arguments[key]) else { return nil }
        guard let date = try? Date(value, strategy: .iso8601) else { throw DelegationToolError.invalid(key) }
        return date
    }

    private static func completionRow(_ record: WorkerCompletionRecord) -> [String: Any] {
        var row: [String: Any] = [
            "delegationID": record.delegationID, "project": record.project, "title": record.title,
            "result": record.result.rawValue, "summary": record.summary, "evidence": record.evidence,
            "origin": record.origin, "endedAt": record.endedAt.ISO8601Format(),
            "closedAt": record.closedAt.ISO8601Format(), "closeReason": record.closeReason,
        ]
        row["goal"] = record.goal
        row["acceptance"] = record.acceptance
        row["nextStep"] = record.nextStep
        row["branch"] = record.branch
        row["revision"] = record.revision
        row["provider"] = record.provider
        row["model"] = record.model
        row["effort"] = record.effort
        row["account"] = record.account
        row["sessionID"] = record.sessionID?.rawValue.uuidString
        row["threadID"] = record.threadID
        row["startedAt"] = record.startedAt?.ISO8601Format()
        return row
    }
}

enum CompletionToolError: LocalizedError {
    case ownProjectOnly, unknownProject

    var errorDescription: String? {
        switch self {
        case .ownProjectOnly:
            "Sessions lesen nur die Abschlüsse ihres eigenen Projekts; das Cockpit ordnet deine Session nicht "
                + "eindeutig zu oder du hast scope „all“ bzw. „project“ angegeben."
        case .unknownProject:
            "Das Cockpit kann dein Projekt nicht zuordnen. Gib „cwd“ (dein absolutes Arbeitsverzeichnis), "
                + "„project“ oder scope „all“ an."
        }
    }
}

enum CompletionToolDefinitions {
    static let name = "cockpit_completions"

    static var tool: [String: Any] {
        [
            "name": name,
            "description": """
            Abgeschlossene Worker, nur lesend, neueste zuerst: Ergebnis, Zusammenfassung, Branch, Revision, \
            Testbelege, Modell, Schließgrund. Sessions sehen nur ihr Projekt. Mit nextCursor weiterlesen.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "result": ["type": "string", "enum": ["erfolg", "teilweise", "abbruch"]],
                    "since": ["type": "string", "description": "ISO 8601, Bericht ab"],
                    "until": ["type": "string", "description": "ISO 8601, Bericht vor"],
                    "scope": ["type": "string", "enum": ["project", "all"], "description": "all nur extern"],
                    "project": ["type": "string", "description": "Name oder ID, nur extern"],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 50],
                    "cursor": ["type": "string"],
                    "cwd": ["type": "string", "description": "Dein absolutes Arbeitsverzeichnis"],
                ],
                "additionalProperties": false,
            ] as [String: Any],
        ]
    }
}
