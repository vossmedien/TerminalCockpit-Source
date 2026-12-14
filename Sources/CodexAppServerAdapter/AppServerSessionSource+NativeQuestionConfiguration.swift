import CodexAppServerClient
import CodexAppServerProtocol
import Foundation

extension AppServerSessionSource {
    public func nativeSessionConfiguration(_ configuration: Data) async throws -> Data {
        try await JSONEncoder().encode(nativeQuestionConfiguration(configuration))
    }

    public func nativeSessionConfiguration(_ configuration: Data, coordinationOnly: Bool) async throws -> Data {
        let config = try await nativeQuestionConfiguration(configuration)
        guard coordinationOnly else { return try JSONEncoder().encode(config) }
        let generation = connectionGeneration
        let response = try await appServerConnection().request(
            method: "config/read", params: JSONValue.object(["includeLayers": .bool(false)]), as: JSONValue.self,
        )
        guard !connectionIsStopping, generation == connectionGeneration,
              let effective = response.objectValue?["config"]?.objectValue,
              let servers = effective["mcp_servers"]?.objectValue,
              servers.keys.allSatisfy({ !$0.contains(".") }),
              config["mcp_servers.terminal_cockpit.enabled"] == .bool(true)
        else { throw CodexAppServerError.invalidMessage("native_lead_configuration_unavailable") }
        return try JSONEncoder().encode(Self.coordinationConfiguration(config, servers: servers))
    }

    /// Native per-thread MCP overrides complement the shell/file sandbox. Cockpit remains the
    /// existing coordination boundary; the approved memory pack and Context7 remain read-only.
    static func coordinationConfiguration(
        _ base: [String: JSONValue],
        servers: [String: JSONValue],
    ) -> [String: JSONValue] {
        var config = base
        for name in servers.keys where name != "terminal_cockpit" && name != "terminal_cockpit_memory" {
            let prefix = "mcp_servers.\(name)"
            if name == "context7" {
                config["\(prefix).enabled_tools"] = .array(["resolve-library-id", "query-docs", "get-library-docs"]
                    .map(JSONValue.string))
            } else {
                config["\(prefix).enabled"] = .bool(false)
            }
        }
        if servers["terminal_cockpit_memory"] != nil || config["mcp_servers.terminal_cockpit_memory.command"] != nil {
            config["mcp_servers.terminal_cockpit_memory.enabled_tools"] = .array(
                ["memory_registry", "memory_search", "memory_read"].map(JSONValue.string),
            )
        }
        config["features.apps"] = .bool(false)
        return config
    }

    /// The account command source carries the existing Cockpit MCP injection. The per-session
    /// server is deliberately separate; copy only that account-scoped entry, never auth/config.
    func nativeQuestionConfiguration(_ data: Data) async throws -> [String: JSONValue] {
        guard !connectionIsStopping else { throw CancellationError() }
        let generation = connectionGeneration
        var config = try JSONDecoder().decode([String: JSONValue].self, from: data)
        guard profile.extraArguments.contains(where: { $0.hasPrefix("mcp_servers.terminal_cockpit.") }) else {
            return config
        }
        let response = try await appServerConnection().request(
            method: "config/read", params: JSONValue.object(["includeLayers": .bool(false)]), as: JSONValue.self,
        )
        guard !connectionIsStopping, generation == connectionGeneration else { throw CancellationError() }
        guard let effective = response.objectValue?["config"]?.objectValue,
              let cockpit = effective["mcp_servers"]?.objectValue?["terminal_cockpit"],
              let fields = cockpit.objectValue, fields["command"]?.stringValue?.isEmpty == false,
              fields["enabled"] == .bool(true),
              fields["env"]?.objectValue?["TERMINAL_COCKPIT_ACCOUNT_ID"]?.stringValue == account.id.rawValue.uuidString
        else { throw CodexAppServerError.invalidMessage("native_cockpit_configuration_mismatch") }
        var servers = config["mcp_servers"]?.objectValue ?? [:]
        // 0.160.1 config/read serializes absent typed MCP options as null. Native config
        // overrides become TOML, which has no null; omit those absent optional fields.
        servers["terminal_cockpit"] = Self.nativeMCPOverrides(cockpit)
        servers.merge(Self.unboundCockpitAliases(effective["mcp_servers"])) { current, _ in current }
        config["mcp_servers"] = .object(servers)
        return try Self.nativeThreadMCPOverrides(config)
    }

    static func nativeThreadMCPOverrides(_ configuration: [String: JSONValue]) throws -> [String: JSONValue] {
        var config = configuration
        guard let value = config["mcp_servers"] else { return config }
        guard let servers = value.objectValue else {
            throw CodexAppServerError.invalidMessage("native_mcp_configuration_invalid_servers")
        }
        config.removeValue(forKey: "mcp_servers")
        // Request overrides follow the backend's CLI flags. Replacing the whole MCP table
        // erases its original session identity; override fields and env variables separately.
        for (name, server) in servers {
            guard !name.contains("."), let fields = nativeMCPOverrides(server).objectValue else {
                throw CodexAppServerError.invalidMessage("native_mcp_configuration_invalid_server")
            }
            let prefix = "mcp_servers.\(name)"
            for (field, value) in fields {
                guard !field.contains(".") else {
                    throw CodexAppServerError.invalidMessage("native_mcp_configuration_invalid_field")
                }
                if field == "env", let environment = value.objectValue {
                    for (key, value) in environment {
                        guard !key.contains(".") else {
                            throw CodexAppServerError.invalidMessage("native_mcp_configuration_invalid_env")
                        }
                        // Only the original backend owns this identity, never the account source.
                        if name == "terminal_cockpit", key == "TERMINAL_COCKPIT_SESSION_ID" {
                            continue
                        }
                        config["\(prefix).env.\(key)"] = value
                    }
                } else {
                    config["\(prefix).\(field)"] = value
                }
            }
        }
        return config
    }

    /// A CODEX_HOME entry registered for external clients (ADR 0035, e.g. `terminal-cockpit`) starts the
    /// same helper without this backend's session identity; its orchestrator calls answer SOURCE_UNAVAILABLE.
    /// Native threads keep only the bound `terminal_cockpit` server.
    static func unboundCockpitAliases(_ servers: JSONValue?) -> [String: JSONValue] {
        guard let servers = servers?.objectValue,
              let command = servers["terminal_cockpit"]?.objectValue?["command"]?.stringValue else { return [:] }
        return servers.filter { name, server in
            name != "terminal_cockpit" && server.objectValue?["command"]?.stringValue == command
        }.mapValues { _ in .object(["enabled": .bool(false)]) }
    }

    static func nativeMCPOverrides(_ value: JSONValue) -> JSONValue {
        guard let fields = value.objectValue else { return value }
        return .object(fields.filter { $0.value != .null }.mapValues(nativeMCPOverrides))
    }
}
