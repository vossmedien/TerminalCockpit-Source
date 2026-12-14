import Foundation
import TerminalAPI

public enum OpenCodeLaunchError: LocalizedError, Equatable {
    case invalidModel
    case emptyPrompt

    public var errorDescription: String? {
        switch self {
        case .invalidModel: "Das OpenCode-Modell muss die Form opencode/<modell> oder opencode-go/<modell> "
            + "ohne Steuerzeichen haben."
        case .emptyPrompt: "Ein OpenCode-Worker braucht einen Auftrag."
        }
    }
}

/// How an OpenCode process runs.
public enum OpenCodeLaunchMode: Equatable, Sendable {
    /// The TUI in a tile, the way Cockpit workers run: the brief as first prompt (`--prompt`, submitted
    /// by itself), later input typed into the tile; `session` reopens the conversation after a restart.
    case interactive(prompt: String?, session: String? = nil)
    /// One headless turn (`opencode run --format json --auto`); `session` continues an earlier one.
    /// The process ends with the turn, so the Cockpit sees the turn's end as the process's end and
    /// continues with another run on the same session, as it does for every goal-less session.
    case worker(prompt: String, session: String?)
}

public struct OpenCodeLaunchRequest: Sendable {
    public let mode: OpenCodeLaunchMode
    public let workingDirectory: URL
    /// The account's own home, e.g. `…/Accounts/<id>/OpenCodeHome`; data and cache live there and are
    /// shared by all of the account's tiles.
    public let home: URL
    /// The tile's own config directory (`XDG_CONFIG_HOME`). Every tile needs its own: the recorded
    /// service port and the plugin config live here, so each tile gets its own OpenCode server and
    /// its own inline model, permissions and MCP environment. Nil keeps the account home's config.
    public var configHome: URL?
    /// The tile's own state directory (`XDG_STATE_HOME`), which holds the managed service registry.
    /// Without it two tiles in one account home share the registry and the second client reaches the
    /// first tile's server (lab 2.11.2026). Defaults to a sibling `state` of `configHome`.
    public var stateHome: URL?
    /// The tile's own goal state file (`OPENCODE_GOAL_STATE_PATH`). The goal plugin writes one JSON
    /// document; two services sharing it would overwrite each other's sessions (review 8, point 6).
    /// The plugin supports exactly this variable, so no foreign code changes.
    public var goalStatePath: URL?
    /// True for a real launch: the service digest is part of the tile's `service.json`. A lookup or a
    /// stop must not rewrite it without replacing the service (review 9, point 8).
    public var writesServiceDigest = true
    /// A removed account keeps its existing home for reading and stopping, but no configuration or
    /// home is created for it (review 3, D5).
    public var provisionsConfiguration = true
    /// `opencode/<id>`.
    public let model: String?
    public var tools: OpenCodeCockpitTools?
    /// The tile's role file; nil for the user's own tiles and lookups of them.
    public var role: OpenCodeRoleInstructions?
    /// The user's real git configuration, so commits keep their identity under the isolated home.
    public var gitConfiguration: URL?
    /// True starts the interactive TUI with OpenCode's native read-only plan agent (`--agent plan`).
    public var startsInPlan = false

    public init(mode: OpenCodeLaunchMode, workingDirectory: URL, home: URL, model: String?) {
        self.mode = mode
        self.workingDirectory = workingDirectory
        self.home = home
        self.model = model
    }
}

/// Builds an OpenCode PTY launch from documented flags and variables only (opencode.ai/docs/cli,
/// probed with 1.19.3 on 17.10.2026): isolated home, no self-update, no `~/.claude` rules.
public struct OpenCodeLaunchPlanner: Sendable {
    public init() {}

    public func makeConfiguration(
        for request: OpenCodeLaunchRequest, executable: URL, environment: [String: String],
    ) throws -> TerminalLaunchConfiguration {
        let model = try request.model.map(Self.validatedModel)
        let inlineConfiguration = OpenCodeConfiguration.json(model: model, tools: request.tools, role: request.role)
        if request.provisionsConfiguration {
            try OpenCodeAccountProvisioning.provision(
                home: request.home, configHome: request.configHome,
                inlineConfiguration: request.writesServiceDigest ? inlineConfiguration : nil,
                linksGlobalRules: request.role?.replacesGlobalRules != true,
            )
        }
        let directory = request.workingDirectory.standardizedFileURL
        let arguments = try Self.arguments(for: request, directory: directory, model: model)
        let configuration = TerminalLaunchConfiguration(
            executable: executable, arguments: arguments, workingDirectory: directory,
            environment: Self.environment(
                request,
                model: model,
                base: environment,
                inlineConfiguration: inlineConfiguration,
            ),
            // The isolated environment is complete; inheriting would bring the user's home back.
            inheritsEnvironment: false, scrollbackLines: 2000,
        )
        try configuration.validate()
        return configuration
    }

    private static func arguments(
        for request: OpenCodeLaunchRequest,
        directory: URL,
        model: String?,
    ) throws -> [String] {
        switch request.mode {
        case let .interactive(prompt, session):
            var arguments = [directory.path]
            if request.startsInPlan {
                arguments += ["--agent", "plan"]
            }
            arguments += session.map { ["--session", $0] } ?? []
            if let prompt, !prompt.isEmpty {
                arguments.append("--prompt=" + submittedPrompt(prompt))
            }
            return arguments
        case let .worker(prompt, session):
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OpenCodeLaunchError.emptyPrompt
            }
            var arguments = ["run", "--standalone", "--format", "json", "--auto"]
            arguments += model.map { ["--model", $0] } ?? []
            arguments += session.map { ["--session", $0] } ?? []
            arguments += ["--", prompt]
            return arguments
        }
    }

    /// Variables of other agents, foreign provider credentials and the user's own OpenCode settings
    /// stay out; the home is the account's. The shared allowlist is the one rule for every OpenCode
    /// process, so a developer shell's `DEEPSEEK_API_KEY` or `HF_TOKEN` never enters an account.
    public static func environment(
        _ request: OpenCodeLaunchRequest, model: String?, base: [String: String],
        inlineConfiguration: String? = nil,
    ) -> [String: String] {
        var environment = OpenCodeEnvironment.base(base)
        let home = request.home.standardizedFileURL.path
        environment["HOME"] = home
        environment["XDG_CONFIG_HOME"] = request.configHome?.standardizedFileURL.path ?? (home + "/.config")
        environment["XDG_DATA_HOME"] = home + "/.local/share"
        environment["XDG_CACHE_HOME"] = home + "/.cache"
        environment["XDG_STATE_HOME"] = request.stateHome?.standardizedFileURL.path
            ?? request.configHome.map {
                $0.deletingLastPathComponent().appending(path: "state", directoryHint: .isDirectory)
                    .standardizedFileURL.path
            }
            ?? (home + "/.local/state")
        environment["OPENCODE_DISABLE_AUTOUPDATE"] = "1"
        environment["OPENCODE_DISABLE_CLAUDE_CODE"] = "1"
        environment["OPENCODE_DISABLE_CLAUDE_CODE_PROMPT"] = "1"
        environment["OPENCODE_CONFIG_CONTENT"] = inlineConfiguration
            ?? OpenCodeConfiguration.json(model: model, tools: request.tools, role: request.role)
        if let goalStatePath = request.goalStatePath {
            environment["OPENCODE_GOAL_STATE_PATH"] = goalStatePath.standardizedFileURL.path
        }
        environment["GIT_CONFIG_GLOBAL"] = request.gitConfiguration?.path
        return environment
    }

    /// The text the TUI receives as its first prompt. 1.19.3 dropped a `--prompt=` value that starts
    /// with "-" (a list) without submitting anything (pty probe 17.10.2026); such a brief gets a heading.
    public static func submittedPrompt(_ prompt: String) -> String {
        prompt.hasPrefix("-") ? "Auftrag:\n" + prompt : prompt
    }

    static func validatedModel(_ value: String) throws -> String {
        let model = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = model.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, OpenCodeLiveModelCatalog.supportedPrefixes.contains(String(parts[0])),
              !parts[1].isEmpty,
              !model.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !model.contains(" ")
        else { throw OpenCodeLaunchError.invalidModel }
        return model
    }
}

/// Finds the `opencode` executable: the login PATH, then the official installer's and Homebrew's places.
public enum OpenCodeExecutableLocator {
    public static func locate(
        environment: [String: String],
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
    )
        -> URL? {
        let candidates = (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/opencode" }
            + [
                home.path + "/.local/bin/opencode", home.path + "/.opencode/bin/opencode",
                "/opt/homebrew/bin/opencode", "/usr/local/bin/opencode",
            ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:))
    }
}
