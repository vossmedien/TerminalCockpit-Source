import Foundation
import TerminalAPI

public enum ClaudeAPIConsoleError: LocalizedError {
    case helperMissing
    case invalidSettings
    case invalidExtensions

    public var errorDescription: String? {
        switch self {
        case .helperMissing: "Der sichere Claude-API-Keyhelper fehlt."
        case .invalidSettings: "Die Claude-API-Einstellungen sind ungültig."
        case .invalidExtensions: "Für die expliziten Claude-Erweiterungen fehlen Kontobindung oder gültige Pfade."
        }
    }
}

/// A presentation bridge only: Claude owns its agent loop, tools, permissions and transcripts.
/// Each submitted turn uses the documented -p path and resumes exactly the same native session.
public struct ClaudeAPIConsolePlanner: Sendable {
    public init() {}

    public func makeConfiguration(
        for original: ClaudeSessionLaunchRequest, executable: URL, environment: [String: String],
        keyHelper: String, python: URL = URL(fileURLWithPath: "/usr/bin/python3"),
        tileID: UUID? = nil, workspaceID: String? = nil,
        additionalDirectories: [URL] = [], pluginDirectories: [URL] = [], mcpConfigurationFiles: [URL] = [],
    ) throws -> TerminalLaunchConfiguration {
        guard !keyHelper.isEmpty else { throw ClaudeAPIConsoleError.helperMissing }
        guard original.configurationDirectory != nil else { throw ClaudeAPIConsoleError.invalidSettings }
        var request = original
        request.settingSources = []
        request.extraEnvironment = ClaudeHostEnvironment.clean(request.extraEnvironment)
        if let workspaceID {
            guard workspaceID.hasPrefix("wrkspc_"), workspaceID.count > 7,
                  workspaceID.dropFirst(7).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
            else { throw ClaudeAPIConsoleError.invalidSettings }
            request.extraEnvironment["ANTHROPIC_CUSTOM_HEADERS"] = "anthropic-workspace-id: " + workspaceID
        }
        var settings: [String: Any] = [:]
        if let configured = request.settings {
            guard let data = configured.data(using: .utf8),
                  let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw ClaudeAPIConsoleError.invalidSettings }
            settings = decoded
        }
        settings["apiKeyHelper"] = keyHelper
        settings["autoMemoryEnabled"] = false
        if let configuredEnvironment = settings["env"] as? [String: String] {
            settings["env"] = ClaudeHostEnvironment.clean(configuredEnvironment)
        }
        request.settings = try String(data: JSONSerialization.data(withJSONObject: settings), encoding: .utf8)
        let native = try ClaudeCLILaunchPlanner().makeConfiguration(
            for: request, executable: executable, environment: environment,
        )
        let extensions = try extensionArguments(
            request: request, additionalDirectories: additionalDirectories,
            pluginDirectories: pluginDirectories, mcpConfigurationFiles: mcpConfigurationFiles,
        )
        return try consoleConfiguration(
            native,
            request: request,
            python: python,
            tileID: tileID,
            extensions: extensions,
        )
    }

    /// The caller supplies already selected, account-authorized sources. Never discover other accounts,
    /// read settings/MCP contents, or broaden tool approvals to make an extension work.
    private func extensionArguments(
        request: ClaudeSessionLaunchRequest, additionalDirectories: [URL],
        pluginDirectories: [URL], mcpConfigurationFiles: [URL],
    ) throws -> [String] {
        var arguments: [String] = []
        for (flag, paths, directoryRequired) in [
            ("--add-dir", additionalDirectories, true), ("--plugin-dir", pluginDirectories, true),
            ("--mcp-config", mcpConfigurationFiles, false),
        ] {
            for path in paths {
                guard request.configurationDirectory != nil, path.isFileURL,
                      !path.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                else { throw ClaudeAPIConsoleError.invalidExtensions }
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path.path, isDirectory: &isDirectory),
                      isDirectory.boolValue == directoryRequired
                else { throw ClaudeAPIConsoleError.invalidExtensions }
                arguments += [flag, path.standardizedFileURL.path]
            }
        }
        return arguments
    }

    private func consoleConfiguration(
        _ native: TerminalLaunchConfiguration, request: ClaudeSessionLaunchRequest, python: URL, tileID: UUID?,
        extensions: [String],
    ) throws -> TerminalLaunchConfiguration {
        let transcript = ClaudeTranscriptStore.transcriptURL(
            sessionID: request.start.sessionID, workingDirectory: request.workingDirectory,
            configurationDirectory: request.configurationDirectory,
        )
        var metadata: [String: Any] = [
            "executable": native.executable.path, "arguments": nativeArguments(native.arguments) + extensions,
            "session": request.start.sessionID.uuidString.lowercased(), "transcript": transcript.path,
            "requiresTranscript": request.start == .resume(request.start.sessionID),
        ]
        if let tileID {
            metadata["readiness"] = ClaudeUsageBridge.apiReadinessURL(forTile: tileID).path
        }
        if let account = request.extraEnvironment[ClaudeUsageBridge.accountVariable] {
            guard let accountID = UUID(uuidString: account),
                  request.configurationDirectory?.standardizedFileURL
                  == ClaudeAuth.accountsDirectory(accountID: accountID).standardizedFileURL
            else { throw ClaudeAPIConsoleError.invalidSettings }
            metadata["cost_account_id"] = accountID.uuidString
            metadata["cost_snapshot"] = ClaudeAPICostSnapshot.url(
                accountID: accountID, sessionID: request.start.sessionID,
            ).path
        }
        guard let serialized = try String(data: JSONSerialization.data(withJSONObject: metadata), encoding: .utf8)
        else { throw ClaudeAPIConsoleError.invalidSettings }
        let configuration = TerminalLaunchConfiguration(
            executable: python,
            arguments: [
                "-u",
                "-c",
                ClaudeAPIConsole.source,
                serialized,
            ],
            workingDirectory: native.workingDirectory, environment: native.environment,
            inheritsEnvironment: false, scrollbackLines: native.scrollbackLines,
        )
        try configuration.validate()
        return configuration
    }

    private func nativeArguments(_ initial: [String]) -> [String] {
        var arguments = initial
        // The bridge chooses new/resume from the native transcript for each submitted turn.
        if let index = arguments.firstIndex(where: { $0 == "--session-id" || $0 == "--resume" }) {
            arguments.removeSubrange(index ... index + 1)
        }
        arguments += [
            "-p",
            "--strict-mcp-config",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--verbose",
            "--permission-prompt-tool",
            "stdio",
            "--permission-prompts",
            "host",
        ]
        // Native print mode owns its tools and instructions; empty setting sources and strict
        // MCP keep unrelated account/project configuration out without Bare's three-tool limit.
        return arguments
    }
}
