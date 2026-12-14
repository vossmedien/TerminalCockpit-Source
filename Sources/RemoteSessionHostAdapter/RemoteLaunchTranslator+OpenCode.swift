import Foundation
import TerminalAPI

/// An OpenCode launch for the other Mac (delegation 3d7927fd). OpenCode keeps everything in its
/// account home and tile folders, which have the same paths there; so the home, `XDG_*` and
/// `OPENCODE_*` values of the local launch go along, still without any name that marks a secret.
/// The Cockpit's MCP server in the inline configuration runs here behind a relay, as for Claude.
extension RemoteLaunchTranslator {
    static let openCodeForwardedNames: Set = ["HOME", "GIT_CONFIG_GLOBAL", "LANG", "LC_ALL"]

    static func forwardsToOpenCode(_ name: String) -> Bool {
        guard !secretMarkers.contains(where: { name.contains($0) }) else { return false }
        return openCodeForwardedNames.contains(name) || name.hasPrefix("XDG_") || name.hasPrefix("OPENCODE_")
    }

    func translateOpenCode(
        _ local: TerminalLaunchConfiguration, for target: Target,
    ) throws -> (configuration: TerminalLaunchConfiguration, commands: [RemoteRelayCommand]) {
        guard let opencode = target.state.opencodePath else {
            throw RemoteCommandError(command: "opencode", status: 127)
        }
        var commands: [RemoteRelayCommand] = []
        var environment = environment(local.environment, target: target)
        for (name, value) in local.environment where Self.forwardsToOpenCode(name) {
            environment[name] = value
        }
        if let content = local.environment["OPENCODE_CONFIG_CONTENT"] {
            environment["OPENCODE_CONFIG_CONTENT"] = try rewriteOpenCodeServers(
                content, relay: target.site.remoteRelayExecutable, local: local, into: &commands,
            )
        }
        var remote = TerminalLaunchConfiguration(
            executable: URL(fileURLWithPath: opencode), arguments: local.arguments,
            workingDirectory: local.workingDirectory, environment: environment, inheritsEnvironment: false,
            scrollbackLines: local.scrollbackLines,
        )
        remote = remote.persisting(TerminalPersistence(key: target.key, remote: target.site.terminalHost))
        return (remote, commands)
    }

    /// Every local MCP server (`mcp.servers.<name>`, `command` as an array) becomes a relay.
    private func rewriteOpenCodeServers(
        _ json: String, relay: String, local: TerminalLaunchConfiguration, into commands: inout [RemoteRelayCommand],
    ) throws -> String {
        guard var root = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              var mcp = root["mcp"] as? [String: Any],
              var servers = mcp["servers"] as? [String: Any] else { return json }
        for (name, value) in servers.sorted(by: { $0.key < $1.key }) {
            guard var server = value as? [String: Any], (server["type"] as? String) == "local",
                  let command = server["command"] as? [String], let executable = command.first else { continue }
            let relayName = register(
                executable: executable, arguments: Array(command.dropFirst()),
                environment: server["environment"] as? [String: String] ?? [:], local: local, into: &commands,
                hint: "mcp-" + name,
            )
            server["command"] = [relay, "relay", relayName]
            server["environment"] = [String: String]()
            servers[name] = server
        }
        mcp["servers"] = servers
        root["mcp"] = mcp
        return try encode(root)
    }
}
