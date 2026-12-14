import CockpitInboxFeature
import Foundation
import SessionInsightFeature

/// TC#229: `cockpit_board_pulse` gives a project lead its board pulse: `RUHIG` or one `HANDLUNG:` line per ticket
/// with its next command. The app derives it in its board slot and writes `board-pulse.json` beside the inbox
/// (`Sources/AppShell/CockpitBoardPulse.swift`); the helper only reads it, for the caller's own project: the
/// session's project, else the board project whose folder holds `cwd`. No GitHub read.
extension DelegationMCPServer {
    /// The whole catalog this server offers; the scheduling tools depend on the coordinator binding.
    var toolCatalog: [[String: Any]] {
        DelegationToolDefinitions.tools + schedulingToolCatalog
            + [BoardPulseToolDefinitions.tool, PeerBusToolDefinitions.tool]
    }

    func boardPulseResult(_ arguments: [String: Any]) throws -> [String: Any] {
        guard let cwd = nonEmpty(arguments["cwd"]), cwd.hasPrefix("/") else { throw DelegationToolError.missing("cwd") }
        let url = BoardPulseFile.url(of: inbox)
        guard let file = BoardPulseFile.read(url) else { throw BoardPulseToolError.missing }
        guard Date().timeIntervalSince(file.generatedAt) <= BoardPulseFile.maxAge else {
            throw BoardPulseToolError.stale(file.generatedAt)
        }
        let session = sessionID.flatMap { id in
            SessionInsightStore(inbox: inbox).read()?.sessions.first { $0.id.lowercased() == id.lowercased() }
        }
        guard let project = file.project(sessionProjectID: session?.projectID, cwd: cwd) else {
            throw BoardPulseToolError.noProject
        }
        let text = project.lines.isEmpty ? "RUHIG" : project.lines.joined(separator: "\n")
        var result = MCPStdio.text(text)
        result["structuredContent"] = [
            "repository": project.repository, "quiet": project.lines.isEmpty, "lines": project.lines,
            "generated_at": file.generatedAt.formatted(.iso8601),
        ]
        return result
    }
}

/// The helper's copy of the app's `CockpitBoardPulse.File`; both sides pin the same JSON in their tests.
struct BoardPulseFile: Codable, Equatable {
    struct Project: Codable, Equatable {
        var projectID: String
        var folder: String
        var repository: String
        var lines: [String]
    }

    var generatedAt: Date
    var projects: [Project]

    /// The app writes every full board pass, at least every 10 min under a low GitHub reserve.
    static let maxAge: TimeInterval = 15 * 60

    static func url(of inbox: DelegationInbox) -> URL {
        inbox.directory.deletingLastPathComponent()
            .appending(path: "BoardPulse", directoryHint: .isDirectory).appending(path: "board-pulse.json")
    }

    static func read(_ url: URL) -> BoardPulseFile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(BoardPulseFile.self, from: data)
    }

    /// The caller's project: a session's own project only (no other project through `cwd`); without a session,
    /// the innermost board folder holding `cwd`.
    func project(sessionProjectID: String?, cwd: String) -> Project? {
        if let id = sessionProjectID?.lowercased() {
            return projects.first { $0.projectID == id }
        }
        return projects.filter { SessionInsightCaller.contains($0.folder, cwd) }
            .max { $0.folder.count < $1.folder.count }
    }
}

enum BoardPulseToolDefinitions {
    static let name = "cockpit_board_pulse"

    static var tool: [String: Any] {
        [
            "name": name,
            // ADR 0071 §3: kept short; the lines carry the commands.
            "description": "Lead-Pulse deines Board-Projekts: RUHIG oder HANDLUNG-Zeilen mit nächstem Befehl. "
                + "Steht ein Ticket begründet, Label grund:<wert> setzen: "
                + "wartet-auf-frage|gate-rot|kein-worker|kontingent|journey-ausstehend|extern.",
            "inputSchema": DelegationToolDefinitions.schema(properties: [
                "cwd": ["type": "string"],
            ], required: ["cwd"]),
        ]
    }
}

enum BoardPulseToolError: LocalizedError {
    case missing, stale(Date), noProject

    var errorDescription: String? {
        switch self {
        case .missing: "Noch kein Pulse: Die App schreibt ihn mit dem nächsten Board-Takt (60 s)."
        case let .stale(date): "Pulse veraltet (Stand \(date.formatted(.iso8601))): Läuft die App mit Board?"
        case .noProject: "Kein Board-Projekt für diese Session oder diesen Ordner."
        }
    }
}
