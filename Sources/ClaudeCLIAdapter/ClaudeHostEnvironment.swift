import Foundation

/// The environment a Claude Code process starts with. The cockpit itself may have been launched
/// from inside another Claude Code session; its markers (child session, messaging socket, host
/// session, provider and effort overrides) must not leak into the sessions it starts.
public enum ClaudeHostEnvironment {
    public static func clean(_ environment: [String: String]) -> [String: String] {
        environment.filter { key, _ in
            !key.hasPrefix("ANTHROPIC_") && !isClaudeKey(key)
        }
    }

    /// The one rule for Claude Code's own variables (`CLAUDECODE`, `CLAUDE_*`), shared by a tile's
    /// launch environment and the Cockpit's start, so the two never drift apart.
    static func isClaudeKey(_ key: String) -> Bool {
        key.hasPrefix("CLAUDE")
    }

    /// Variables only a running Claude Code session sets; without one of them nothing is inherited
    /// and a `CLAUDE_*` value the user set on purpose (e.g. `CLAUDE_CONFIG_DIR`) stays.
    static let sessionMarkers: Set = ["CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CLAUDE_PID"]

    /// What a Claude Code session hands the commands it runs (2.1.285): `CLAUDECODE`, `CLAUDE_CODE_*`
    /// with its messaging socket and token, `CLAUDE_PID`, `CLAUDE_EFFORT`, its `AI_AGENT`, and for
    /// its Bash tool `GIT_EDITOR=true` (a shell tile would commit without an editor), trace context,
    /// `GIT_CONFIG_PARAMETERS` and a temporary folder inside the session's own. A Cockpit started
    /// from inside a session sheds them before it starts anything itself.
    public static func inheritedSessionKeys(in environment: [String: String]) -> [String] {
        guard environment.keys.contains(where: sessionMarkers.contains) else { return [] }
        return environment.compactMap { key, value in
            let inherited = isClaudeKey(key) || (key == "AI_AGENT" && value.hasPrefix("claude-code"))
                || (key == "GIT_EDITOR" && value == "true")
                || ["TRACEPARENT", "TRACESTATE", "GIT_CONFIG_PARAMETERS"].contains(key)
                || (temporaryKeys.contains(key) && isSessionTemporary(value))
            return inherited ? key : nil
        }.sorted()
    }

    /// Temporary folders the sandbox of a session's Bash tool points into its own folder.
    public static let temporaryKeys: Set = ["TMPDIR", "TEMP", "TMP", "TMPPREFIX"]

    /// `/tmp/claude-<uid>/…` (or under `/private/tmp`), where a session keeps its own temporary files.
    static func isSessionTemporary(_ path: String) -> Bool {
        let path = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
        guard path.hasPrefix("/tmp/claude-") else { return false }
        let owner = path.dropFirst("/tmp/claude-".count).prefix { $0 != "/" }
        return !owner.isEmpty && owner.allSatisfy(\.isNumber)
    }
}
