import Foundation
import TerminalAPI

public enum ClaudeLaunchError: LocalizedError, Equatable {
    case invalidModel
    case invalidName
    case configurationDirectoryUnavailable
    case invalidPrompt

    public var errorDescription: String? {
        switch self {
        case .invalidModel: "Das Claude-Modell ist leer oder enthält Steuerzeichen."
        case .invalidName: "Der Claude-Sitzungsname ist leer oder enthält Steuerzeichen."
        case .configurationDirectoryUnavailable: "Das Claude-Konfigurationsverzeichnis ist nicht erreichbar."
        case .invalidPrompt: "Der erste Claude-Prompt ist leer oder enthält Steuerzeichen."
        }
    }
}

/// Builds a PTY launch using only documented Claude Code flags and an explicit session identity.
public struct ClaudeCLILaunchPlanner: Sendable {
    /// Claude Code 2.1.285 predicts the next prompt after a turn and draws it dim in the empty input
    /// line; read as the user's draft, it held answers from the iPhone back for five minutes until
    /// they failed (30.09.2026). The Cockpit types into its tiles, so they start without it: the
    /// variable wins over the account's feature flag and the user's setting (probed 30.09.2026).
    public static let promptSuggestionVariable = "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION"
    /// Default model for Claude Code subagents (TC#315, user rule 06.12.2026): subagents default to Sonnet
    /// instead of inheriting Opus, while an explicit subagent `model` parameter still takes precedence.
    public static let subagentModelVariable = "CLAUDE_CODE_SUBAGENT_MODEL"
    public static let defaultSubagentModel = "sonnet"

    public init() {}

    public func makeConfiguration(
        for request: ClaudeSessionLaunchRequest,
        executable: URL,
        environment: [String: String],
    ) throws -> TerminalLaunchConfiguration {
        var arguments = ["--permission-mode", request.permissionMode.rawValue]
        if request.offersBypassPermissions {
            arguments.append("--allow-dangerously-skip-permissions")
        }
        switch request.start {
        case let .new(id): arguments += ["--session-id", id.uuidString.lowercased()]
        case let .resume(id): arguments += ["--resume", id.uuidString.lowercased()]
        }
        if let model = request.model {
            try arguments += ["--model", validated(model, error: .invalidModel)]
        }
        if let effort = request.effort {
            arguments += ["--effort", effort.rawValue]
        }
        if let name = request.name {
            try arguments += ["--name", validated(name, error: .invalidName)]
        }
        arguments += try Self.extensionArguments(request)
        var launchEnvironment = Self.baseLaunchEnvironment(from: environment, request: request)
        if let directory = request.configurationDirectory {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { throw ClaudeLaunchError.configurationDirectoryUnavailable }
            launchEnvironment["CLAUDE_CONFIG_DIR"] = directory.standardizedFileURL.path
        } else {
            launchEnvironment.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        }
        let configuration = TerminalLaunchConfiguration(
            executable: executable,
            arguments: arguments,
            workingDirectory: request.workingDirectory.standardizedFileURL,
            environment: launchEnvironment,
            // The cleaned environment is complete; inheriting would bring the host markers back.
            inheritsEnvironment: false,
            scrollbackLines: 2000,
        )
        try configuration.validate()
        return configuration
    }

    /// Status line settings, the compaction window and the Cockpit's own MCP tools.
    private static func extensionArguments(_ request: ClaudeSessionLaunchRequest) throws -> [String] {
        var arguments: [String] = []
        if let window = request.autoCompactWindow {
            arguments += ["--autocompact", window]
        }
        if let settings = request.settings {
            arguments += ["--settings", settings]
        }
        if let mcpConfiguration = request.mcpConfiguration {
            arguments += ["--mcp-config", mcpConfiguration]
        }
        if !request.allowedTools.isEmpty {
            arguments += ["--allowedTools", request.allowedTools.joined(separator: ",")]
        }
        if !request.disallowedTools.isEmpty {
            arguments += ["--disallowedTools", request.disallowedTools.joined(separator: ",")]
        }
        if let sources = request.settingSources {
            arguments += ["--setting-sources", sources.joined(separator: ",")]
        }
        // Never the text itself: argv is what `pkill -f` matches (TC#126, `ClaudePromptFile`).
        if let prompt = request.appendSystemPrompt {
            let file = try ClaudePromptFile.write(
                prompt, forTile: ClaudePromptFile.key(of: request),
                directory: request.systemPromptDirectory ?? ClaudeUsageBridge.directory,
            )
            arguments += [ClaudePromptFile.flag, file.path]
        }
        if request.rendersSystemPromptFresh {
            arguments += ["--system-prompt-snapshot", "off"]
        }
        // Last and after `--`: a variadic flag such as `--allowedTools` would take it as one of its values.
        if let prompt = request.initialPrompt {
            // Control characters (Cc) only: an emoji's joiner (Cf) is fine on the command line.
            guard !prompt.isEmpty, !prompt.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
            else { throw ClaudeLaunchError.invalidPrompt }
            arguments += ["--", prompt]
        }
        return arguments
    }

    private static func baseLaunchEnvironment(
        from environment: [String: String], request: ClaudeSessionLaunchRequest,
    ) -> [String: String] {
        var launchEnvironment = ClaudeHostEnvironment.clean(environment)
        launchEnvironment[Self.promptSuggestionVariable] = "false"
        launchEnvironment[Self.subagentModelVariable] = Self.defaultSubagentModel
        // Only the request marks a worker; a Cockpit started from a worker's shell must not pass it on.
        ClaudeWorkerRemovalGuard.markVariables.forEach { launchEnvironment.removeValue(forKey: $0) }
        launchEnvironment.merge(request.extraEnvironment) { _, new in new }
        return launchEnvironment
    }

    private func validated(_ value: String, error: ClaudeLaunchError) throws -> String {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              !normalized.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw error
        }
        return normalized
    }
}
