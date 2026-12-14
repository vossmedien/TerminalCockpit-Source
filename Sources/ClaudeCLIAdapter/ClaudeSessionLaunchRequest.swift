import Foundation

public enum ClaudeSessionStart: Equatable, Sendable {
    case new(UUID)
    case resume(UUID)

    public var sessionID: UUID {
        switch self {
        case let .new(id), let .resume(id): id
        }
    }
}

public enum ClaudePermissionMode: String, CaseIterable, Sendable {
    case manual
    case plan
    case acceptEdits
    case dontAsk
    case auto
    /// Matches a Codex session with full access and no approvals.
    case bypassPermissions
}

public enum ClaudeEffort: String, CaseIterable, Sendable {
    case low
    case medium
    case high
    case xhigh
    case max
    case ultracode
}

/// Describes one native Claude Code CLI process, without borrowing a Codex thread or Goal ID.
public struct ClaudeSessionLaunchRequest: Sendable {
    public let start: ClaudeSessionStart
    public let workingDirectory: URL
    public let configurationDirectory: URL?
    public let model: String?
    public let effort: ClaudeEffort?
    public var permissionMode: ClaudePermissionMode
    public let name: String?
    /// Extra `--settings` JSON, e.g. the Cockpit's status line for quota reporting.
    public var settings: String?
    public var extraEnvironment: [String: String] = [:]
    /// `--mcp-config` JSON with additional MCP servers, e.g. the Cockpit's coordinator tools.
    public var mcpConfiguration: String?
    /// Tools Claude may use without asking, e.g. those of the Cockpit's own MCP server.
    public var allowedTools: [String] = []
    /// `--disallowedTools`: tools Claude may not use at all, e.g. a project lead's writing subagents.
    public var disallowedTools: [String] = []
    /// `--setting-sources`: which settings files load; nil loads all.
    public var settingSources: [String]?
    /// A standing instruction beside Claude's own system prompt. It reaches the CLI as a 0600 file
    /// (`--append-system-prompt-file`), never on the command line (`ClaudePromptFile`).
    public var appendSystemPrompt: String?
    /// Where that file goes; nil is the bridge directory. Tests pass their own.
    public var systemPromptDirectory: URL?
    /// `--system-prompt-snapshot off`: a resumed conversation otherwise gets the prompt recorded with its
    /// first request, not this launch's (`ClaudePromptSnapshot`).
    public var rendersSystemPromptFresh = false
    /// `--allow-dangerously-skip-permissions`: a session started in plan mode may switch to bypass
    /// when its plan is approved (Claude 2.1.296 then offers "Yes, and switch to BYPASS PERMISSIONS").
    public var offersBypassPermissions = false
    /// `--autocompact`: the session compacts at this window ("400k") instead of the model's own.
    public var autoCompactWindow: String?
    /// The first prompt, after `--` at the end of argv: a new worker's `/goal <condition>` (TC#211). Claude
    /// Code runs it as a slash command at start, so the goal is set without a keystroke in the composer.
    public var initialPrompt: String?

    public init(
        start: ClaudeSessionStart,
        workingDirectory: URL,
        configurationDirectory: URL? = nil,
        model: String? = nil,
        effort: ClaudeEffort? = nil,
        permissionMode: ClaudePermissionMode = .manual,
        name: String? = nil,
    ) {
        self.start = start
        self.workingDirectory = workingDirectory
        self.configurationDirectory = configurationDirectory
        self.model = model
        self.effort = effort
        self.permissionMode = permissionMode
        self.name = name
    }

    /// Adds a paragraph to `appendSystemPrompt`; several standing instructions share the one flag.
    public mutating func addSystemInstruction(_ text: String) {
        appendSystemPrompt = [appendSystemPrompt, text].compactMap(\.self).joined(separator: "\n\n")
    }
}
