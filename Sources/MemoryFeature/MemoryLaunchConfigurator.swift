import CoreDomain
import Foundation

public enum MemoryLaunchConfigurationError: LocalizedError, Equatable {
    case helperUnavailable
    case packUnavailable

    public var errorDescription: String? {
        switch self {
        case .helperUnavailable:
            String(
                localized: "Der geschützte Memory-Helfer ist nicht verfügbar. Das Pack wurde nicht geladen.",
                bundle: .main,
            )
        case .packUnavailable:
            String(localized: "Der freigegebene Memory-Ordner ist nicht mehr erreichbar.", bundle: .main)
        }
    }
}

public struct MemoryLaunchConfigurator: Sendable {
    public static let serverName = "terminal_cockpit_memory"

    public static let delegationServerName = "terminal_cockpit"

    private let serverExecutableURL: URL?
    private let delegationInbox: URL?

    /// `delegationInbox` adds the coordinator tools (`cockpit_delegate`, `cockpit_report`,
    /// `cockpit_sessions`, `cockpit_note`, `cockpit_orchestrator_message`, `cockpit_orchestrator_status`)
    /// to every session, served by the same helper.
    public init(serverExecutableURL: URL?, delegationInbox: URL? = nil) {
        self.serverExecutableURL = serverExecutableURL
        self.delegationInbox = delegationInbox
    }

    public func arguments(for configuration: MemoryPackConfiguration) throws -> [String] {
        let configuration = try nativeConfiguration(for: configuration)
        var arguments = configuration.disabledFeatures.flatMap { ["--disable", $0] }
        for override in configuration.overrides {
            arguments += self.override(override.key, value: override.value.toml)
        }
        return arguments
    }

    public func backendConfigurationData(for memory: MemoryPackConfiguration) throws -> Data {
        let configuration = try nativeConfiguration(for: memory)
        var result: [String: Any] = [:]
        if !configuration.disabledFeatures.isEmpty {
            result["features"] = Dictionary(uniqueKeysWithValues: configuration.disabledFeatures.map { ($0, false) })
        }
        for override in configuration.overrides {
            Self.insert(override.value.json, path: override.key.split(separator: ".").map(String.init), into: &result)
        }
        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    }

    /// The coordinator tools for all sessions of one account's app-server; the account ID tells
    /// the Cockpit which account's session asked.
    public func delegationArguments(accountID: String) -> [String] {
        guard let serverExecutableURL, let delegationInbox,
              FileManager.default.isExecutableFile(atPath: serverExecutableURL.path)
        else { return [] }
        let prefix = "mcp_servers.\(Self.delegationServerName)"
        let overrides: [(String, NativeValue)] = [
            ("\(prefix).command", .string(serverExecutableURL.path)),
            ("\(prefix).enabled", .bool(true)),
            ("\(prefix).default_tools_approval_mode", .string("approve")),
            ("\(prefix).env.TERMINAL_COCKPIT_DELEGATION_INBOX", .string(delegationInbox.path)),
            ("\(prefix).env.TERMINAL_COCKPIT_ACCOUNT_ID", .string(accountID)),
        ]
        return overrides.flatMap { override($0.0, value: $0.1.toml) }
    }

    public static let nativeMemoryDisabledArguments = [
        "--disable", "memories",
        "-c", "memories.use_memories=false",
        "-c", "memories.generate_memories=false",
    ]
}

private extension MemoryLaunchConfigurator {
    struct NativeConfiguration {
        let disabledFeatures: [String]
        let overrides: [(key: String, value: NativeValue)]
    }

    enum NativeValue {
        case bool(Bool)
        case string(String)
        case strings([String])

        var json: Any {
            switch self {
            case let .bool(value): value
            case let .string(value): value
            case let .strings(value): value
            }
        }

        var toml: String {
            switch self {
            case let .bool(value): value ? "true" : "false"
            case let .string(value): MemoryLaunchConfigurator.tomlString(value)
            case let .strings(values):
                "[" + values.map(MemoryLaunchConfigurator.tomlString).joined(separator: ",") + "]"
            }
        }
    }

    func nativeConfiguration(for configuration: MemoryPackConfiguration) throws -> NativeConfiguration {
        var overrides: [(key: String, value: NativeValue)] = [
            ("memories.use_memories", .bool(false)),
            ("memories.generate_memories", .bool(false)),
        ]
        guard configuration.isEnabled else {
            return .init(disabledFeatures: ["memories"], overrides: overrides)
        }
        guard let rootPath = configuration.approvedRootPath else {
            throw MemoryLaunchConfigurationError.packUnavailable
        }
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard rootURL.path == rootURL.resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: rootURL.path)
        else { throw MemoryLaunchConfigurationError.packUnavailable }
        guard let serverExecutableURL,
              FileManager.default.isExecutableFile(atPath: serverExecutableURL.path)
        else { throw MemoryLaunchConfigurationError.helperUnavailable }

        let prefix = "mcp_servers.\(Self.serverName)"
        overrides += [
            ("\(prefix).command", .string(serverExecutableURL.path)),
            ("\(prefix).enabled", .bool(true)),
            ("\(prefix).default_tools_approval_mode", .string("approve")),
            ("\(prefix).enabled_tools", .strings(["memory_registry", "memory_search", "memory_read"])),
            ("\(prefix).env.TERMINAL_COCKPIT_MEMORY_ROOT", .string(rootURL.path)),
            ("\(prefix).env.TERMINAL_COCKPIT_MEMORY_SCOPE", .string(configuration.scope.rawValue)),
        ]
        return .init(disabledFeatures: ["memories"], overrides: overrides)
    }

    static func insert(_ value: Any, path: [String], into object: inout [String: Any]) {
        guard let head = path.first else { return }
        if path.count == 1 {
            object[head] = value
            return
        }
        var child = object[head] as? [String: Any] ?? [:]
        insert(value, path: Array(path.dropFirst()), into: &child)
        object[head] = child
    }

    func override(_ key: String, value: String) -> [String] {
        ["-c", "\(key)=\(value)"]
    }
}

public extension MemoryLaunchConfigurator {
    /// A TOML basic string for a Codex `-c key=value` override: quotes, backslashes, line breaks and
    /// other control characters are escaped; every other character, umlauts too, stays as it is.
    static func tomlString(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x08: result += "\\b"
            case 0x09: result += "\\t"
            case 0x0A: result += "\\n"
            case 0x0C: result += "\\f"
            case 0x0D: result += "\\r"
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            case 0x00 ... 0x1F, 0x7F:
                result += String(format: "\\u%04X", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}
