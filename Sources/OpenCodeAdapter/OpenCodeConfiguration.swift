import Foundation

/// The Cockpit's MCP server for an OpenCode session, so a worker can call `cockpit_report` and
/// `cockpit_note` like a Claude or Codex worker (same helper, same variables as `ClaudeCockpitTools`).
public struct OpenCodeCockpitTools: Equatable, Sendable {
    public static let serverName = "terminal_cockpit"
    public let helper: URL
    public let inbox: URL
    public let sessionID: String?
    public let accountID: String?

    public init(helper: URL, inbox: URL, sessionID: String?, accountID: String?) {
        self.helper = helper
        self.inbox = inbox
        self.sessionID = sessionID
        self.accountID = accountID
    }

    var server: [String: Any] {
        var environment = ["TERMINAL_COCKPIT_DELEGATION_INBOX": inbox.path]
        environment["TERMINAL_COCKPIT_SESSION_ID"] = sessionID
        environment["TERMINAL_COCKPIT_ACCOUNT_ID"] = accountID
        return ["type": "local", "command": [helper.path], "disabled": false, "environment": environment]
    }
}

/// A lead's or worker's Cockpit role text for its tile (`CockpitRoleFiles`), as a file the tile's inline
/// config lists under `instructions` (opencode.ai/v2/docs/instructions, OpenCode 2.2.5): entries of
/// every config document are combined, load after the `AGENTS.md` files and are re-read before each
/// model request, so a changed role file reaches a running session too. `replacesGlobalRules` drops
/// the account's global `AGENTS.md` from the tile's own config, as a Claude role tile drops the
/// global `CLAUDE.md` (`excludesGlobalRules`); the worktree's own `AGENTS.md` always stays.
public struct OpenCodeRoleInstructions: Equatable, Sendable {
    public let file: URL
    public let replacesGlobalRules: Bool

    public init(file: URL, replacesGlobalRules: Bool) {
        self.file = file
        self.replacesGlobalRules = replacesGlobalRules
    }
}

/// The role file in a tile home, beside `.config`: written at the tile's start and resume, read by every
/// launch of that tile. The file name holds whether it replaces the account's global `AGENTS.md`; the
/// user's own tiles have none. Synchronous file I/O: callers run it off the main thread.
public extension OpenCodeRoleInstructions {
    private static let replacingFile = "replaces-global-rules.md"
    private static let addingFile = "adds-to-global-rules.md"

    static func directory(configHome: URL) -> URL {
        configHome.deletingLastPathComponent().appending(path: "Role", directoryHint: .isDirectory)
    }

    static func stored(configHome: URL) -> OpenCodeRoleInstructions? {
        let directory = directory(configHome: configHome)
        return [(replacingFile, true), (addingFile, false)].lazy
            .map { (file: directory.appending(path: $0.0), replaces: $0.1) }
            .first { FileManager.default.fileExists(atPath: $0.file.path) }
            .map { OpenCodeRoleInstructions(file: $0.file, replacesGlobalRules: $0.replaces) }
    }

    /// Writes the tile's role text, or removes it for a tile without a role.
    static func store(_ role: (text: String, replacesGlobalRules: Bool)?, configHome: URL) throws {
        let directory = directory(configHome: configHome)
        let keep = role.map { $0.replacesGlobalRules ? replacingFile : addingFile }
        for name in [replacingFile, addingFile] where name != keep {
            let file = directory.appending(path: name)
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        }
        guard let role, let keep else { return }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        try Data(role.text.utf8).write(to: directory.appending(path: keep), options: .atomic)
    }
}

/// The inline `OPENCODE_CONFIG_CONTENT` of a Cockpit session (opencode.ai/docs/config, /permissions,
/// /share, /mcp-servers; probed with 1.19.3). Only the free OpenCode Zen provider is enabled, sharing
/// and self-update are off, and nothing outside the working folder may be touched: `--auto` approves
/// every `ask` but never an explicit `deny`, so the limits are denials. Ceiling: a shell command can
/// still name an outside path inside its own text; the worktree and the denied commands are the
/// boundary, as for other workers, not a sandbox.
enum OpenCodeConfiguration {
    /// Pushing, merging and deleting outside the worker's own branch belong to the lead (AGENTS.md).
    static let deniedCommands = [
        "git push*", "git merge*", "git rebase*", "git reset --hard*", "git worktree remove*", "git branch -D*",
        "rm -rf /*", "rm -rf ~*", "sudo *", "curl * | *sh*",
    ]

    static func object(
        model: String?, tools: OpenCodeCockpitTools?, role: OpenCodeRoleInstructions? = nil,
    ) -> [String: Any] {
        var bash = ["*": "allow"]
        for command in deniedCommands {
            bash[command] = "deny"
        }
        var object: [String: Any] = [
            "$schema": "https://opencode.ai/config.json",
            "autoupdate": false,
            "share": "disabled",
            "plugins": [OpenCodeAccountProvisioning.goalPlugin],
            // Zen (`opencode`) and the Go plan (`opencode-go`): the model ID names the provider.
            "enabled_providers": ["opencode", "opencode-go"],
            "permission": [
                "edit": "allow", "bash": bash, "external_directory": "deny", "webfetch": "allow",
            ] as [String: Any],
        ]
        object["model"] = model
        if let role {
            object["instructions"] = [role.file.standardizedFileURL.path]
        }
        if let tools {
            object["mcp"] = ["servers": [OpenCodeCockpitTools.serverName: tools.server]]
        }
        return object
    }

    static func json(model: String?, tools: OpenCodeCockpitTools?, role: OpenCodeRoleInstructions? = nil) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object(model: model, tools: tools, role: role),
            options: [.sortedKeys, .withoutEscapingSlashes],
        ) else { return "{}" }
        return String(bytes: data, encoding: .utf8) ?? "{}"
    }
}
