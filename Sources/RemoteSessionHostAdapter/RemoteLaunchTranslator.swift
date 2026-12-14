import Foundation
import TerminalAPI
import TerminalHostProtocol

/// A command the app runs on this Mac for a session on the other Mac (ADR 0063). It keeps the
/// environment of the original local launch, which never leaves this Mac.
public struct RemoteRelayCommand: Equatable, Sendable {
    public let name: String
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    public let directory: String

    public init(
        name: String,
        executable: String,
        arguments: [String],
        environment: [String: String],
        directory: String,
    ) {
        self.name = name
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.directory = directory
    }
}

/// Rewrites a local Claude launch for the other Mac. Its environment there is built only from that
/// Mac's login values and a short positive list of this launch's own values; everything else, such
/// as tokens in this Mac's login shell, stays here. Hook, status-line and MCP commands the launch
/// names run on this Mac through `relay <name>`, so the app's tools and records stay where they are.
public struct RemoteLaunchTranslator: Sendable {
    public struct Target: Sendable {
        public let site: RemoteHostSite
        public let state: RemoteHostState
        public let token: String
        public let key: String
        public let runtime: RemoteRuntime

        public init(
            site: RemoteHostSite, state: RemoteHostState, token: String, key: String, runtime: RemoteRuntime = .claude,
        ) {
            self.site = site
            self.state = state
            self.token = token
            self.key = key
            self.runtime = runtime
        }
    }

    /// Exact names taken over from the local launch, besides `TERMINAL_COCKPIT_*`.
    static let forwardedNames: Set = [
        "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION", "CLAUDE_CODE_ENABLE_TODO_TOOLS",
        "CLAUDE_CODE_SUBAGENT_MODEL", "LANG", "LC_ALL",
    ]
    static let secretMarkers = ["TOKEN", "SECRET", "KEY", "PASSWORD", "CREDENTIAL"]

    public init() {}

    public func translate(
        _ local: TerminalLaunchConfiguration, for target: Target,
    ) throws -> (configuration: TerminalLaunchConfiguration, commands: [RemoteRelayCommand]) {
        if target.runtime == .openCode {
            return try translateOpenCode(local, for: target)
        }
        guard let claude = target.state.claudePath else { throw RemoteCommandError(command: "claude", status: 127) }
        var commands: [RemoteRelayCommand] = []
        var arguments = local.arguments
        let relay = target.site.remoteRelayExecutable
        for (index, argument) in arguments.enumerated() where index > 0 {
            switch arguments[index - 1] {
            case "--settings":
                arguments[index] = try rewriteSettings(argument, relay: relay, local: local, into: &commands)
            case "--mcp-config":
                arguments[index] = try rewriteServers(argument, relay: relay, local: local, into: &commands)
            default:
                continue
            }
        }
        for index in arguments.indices.dropFirst() where arguments[index - 1] == "--settings" {
            arguments[index] = try rewriteSettings(
                arguments[index], relay: relay, local: local, into: &commands, late: true,
            )
        }
        try inlinePromptFile(&arguments)
        var remote = TerminalLaunchConfiguration(
            executable: URL(fileURLWithPath: claude), arguments: arguments, workingDirectory: local.workingDirectory,
            environment: environment(local.environment, target: target), inheritsEnvironment: false,
            scrollbackLines: local.scrollbackLines,
        )
        remote = remote.persisting(TerminalPersistence(key: target.key, remote: target.site.terminalHost))
        return (remote, commands)
    }

    /// The prompt file a local tile reads (TC#126) does not exist on the other Mac; there the text goes
    /// back on the command line until the site gets its own file.
    func inlinePromptFile(_ arguments: inout [String]) throws {
        guard let index = arguments.firstIndex(of: "--append-system-prompt-file") else { return }
        guard arguments.indices.contains(index + 1),
              let text = try? String(contentsOf: URL(fileURLWithPath: arguments[index + 1]), encoding: .utf8)
        else { throw RemoteCommandError(command: "read --append-system-prompt-file", status: 2) }
        arguments.replaceSubrange(index ... index + 1, with: ["--append-system-prompt", text])
    }

    func environment(_ local: [String: String], target: Target) -> [String: String] {
        var result = local.filter { name, _ in
            Self.forwardedNames.contains(name) || (name.hasPrefix("TERMINAL_COCKPIT_")
                && !Self.secretMarkers.contains { name.contains($0) })
        }
        let home = NSHomeDirectory()
        result["HOME"] = home
        result["USER"] = target.site.remoteUser
        result["LOGNAME"] = target.site.remoteUser
        result["SHELL"] = "/bin/zsh"
        result["PATH"] = target.state.path
        result["TMPDIR"] = target.state.temporaryDirectory
        result[HostRelay.socketVariable] = target.site.remoteRelaySocket
        result[HostRelay.tokenVariable] = target.token
        result[HostRelay.executableVariable] = target.site.remoteRelayExecutable
        return result
    }

    /// Hook scripts added while remote tiles were running (TC#126 kill guard). A reattached process keeps
    /// the relay names of its start, which number commands in order; these come after all others, so the
    /// status line and the MCP servers keep their numbers.
    static let lateCommands = ["/kill-guard.sh"]

    /// Every `{"type": "command", "command": …}` (hooks, status line) becomes a relay of that command; a
    /// pass with `late` takes only `lateCommands`, the other pass everything else.
    private func rewriteSettings(
        _ json: String, relay: String, local: TerminalLaunchConfiguration, into commands: inout [RemoteRelayCommand],
        late: Bool = false,
    ) throws -> String {
        func walk(_ value: Any) -> Any {
            if var object = value as? [String: Any] {
                if object["type"] as? String == "command", let command = object["command"] as? String {
                    guard Self.lateCommands.contains(where: command.contains) == late else { return object }
                    let name = register(
                        executable: "/bin/sh", arguments: ["-c", command], environment: [:], local: local,
                        into: &commands,
                    )
                    object["command"] = "\(RemoteCommandRunner.shellQuoted(relay)) relay \(name)"
                    return object
                }
                // Sorted, so a relaunch numbers the same commands the same as the running process.
                for name in object.keys.sorted() {
                    object[name] = object[name].map(walk)
                }
                return object
            }
            if let array = value as? [Any] {
                return array.map(walk)
            }
            return value
        }
        return try encode(walk(JSONSerialization.jsonObject(with: Data(json.utf8))))
    }

    /// Every stdio server of the launch's own MCP configuration runs here behind a relay.
    private func rewriteServers(
        _ json: String, relay: String, local: TerminalLaunchConfiguration, into commands: inout [RemoteRelayCommand],
    ) throws -> String {
        guard var root = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              var servers = root["mcpServers"] as? [String: Any] else { return json }
        for (name, value) in servers.sorted(by: { $0.key < $1.key }) {
            guard var server = value as? [String: Any], let command = server["command"] as? String,
                  (server["type"] as? String ?? "stdio") == "stdio" else { continue }
            let relayName = register(
                executable: command, arguments: server["args"] as? [String] ?? [],
                environment: server["env"] as? [String: String] ?? [:], local: local, into: &commands,
                hint: "mcp-" + name,
            )
            server["command"] = relay
            server["args"] = ["relay", relayName]
            server["env"] = [String: String]()
            servers[name] = server
        }
        root["mcpServers"] = servers
        return try encode(root)
    }

    func register(
        executable: String, arguments: [String], environment: [String: String], local: TerminalLaunchConfiguration,
        into commands: inout [RemoteRelayCommand], hint: String = "command",
    ) -> String {
        let command = RemoteRelayCommand(
            name: "", executable: executable, arguments: arguments,
            environment: local.environment.merging(environment) { $1 }, directory: local.workingDirectory.path,
        )
        if let existing = commands.first(where: {
            $0.executable == command.executable && $0.arguments == command.arguments
                && $0.environment == command.environment
        }) {
            return existing.name
        }
        let cleaned = String(hint.unicodeScalars.filter { HostRelay.isValidName(String($0)) }.prefix(40))
        let name = "\(cleaned)-\(commands.count + 1)"
        commands.append(.init(
            name: name, executable: executable, arguments: arguments, environment: command.environment,
            directory: command.directory,
        ))
        return name
    }

    func encode(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(bytes: data, encoding: .utf8) ?? ""
    }
}
