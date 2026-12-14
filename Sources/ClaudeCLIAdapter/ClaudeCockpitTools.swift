import Foundation

/// The Cockpit's coordinator tools (`cockpit_delegate`, `cockpit_report`, `cockpit_sessions`,
/// `cockpit_note`, the informational `cockpit_orchestrator_message`/`cockpit_orchestrator_status` and the
/// read-only, project-scoped `cockpit_history_search`)
/// for a Claude session, served by the helper bundled with the app. Acting tools still ask first.
public enum ClaudeCockpitTools {
    public static let serverName = "terminal_cockpit"
    public static let allowedTools = [
        "mcp__terminal_cockpit__cockpit_delegate",
        "mcp__terminal_cockpit__cockpit_report",
        "mcp__terminal_cockpit__cockpit_sessions",
        "mcp__terminal_cockpit__cockpit_note",
        "mcp__terminal_cockpit__cockpit_orchestrator_message",
        "mcp__terminal_cockpit__cockpit_orchestrator_status",
        "mcp__terminal_cockpit__cockpit_history_search",
    ]

    /// `--mcp-config` JSON, or nil when the helper is missing (e.g. in a test build).
    /// The account binds the helper's caller identity; without it the orchestrator tools answer SOURCE_UNAVAILABLE.
    public static func configuration(helper: URL, inbox: URL, sessionID: String?, accountID: String? = nil) -> String? {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { return nil }
        var environment = ["TERMINAL_COCKPIT_DELEGATION_INBOX": inbox.path]
        environment["TERMINAL_COCKPIT_SESSION_ID"] = sessionID
        environment["TERMINAL_COCKPIT_ACCOUNT_ID"] = accountID
        let object: [String: Any] = [
            "mcpServers": [serverName: ["type": "stdio", "command": helper.path, "args": [], "env": environment]],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        return String(bytes: data, encoding: .utf8)
    }
}
