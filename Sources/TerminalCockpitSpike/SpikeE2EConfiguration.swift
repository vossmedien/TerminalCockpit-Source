import CodexRuntime
import Foundation

struct SpikeE2EConfiguration: Equatable, Sendable {
    static let supportedCodexVersion = "codex-cli 0.146.1"

    let runIdentifier: UUID
    let codexExecutable: URL
    let profileHome: URL
    let logDirectory: URL
    let allowEphemeralTrustPrompt: Bool
    let workingDirectory: URL
    let reportURL: URL
    let stageTimeoutSeconds: Int

    var stageTimeout: Duration {
        .seconds(stageTimeoutSeconds)
    }

    var expectedWorkingDirectoryName: String {
        "terminal-cockpit-e2e-\(runIdentifier.uuidString.lowercased())"
    }

    var expectedReportName: String {
        "\(expectedWorkingDirectoryName).json"
    }

    var runtimeProfile: CodexRuntimeProfile {
        CodexRuntimeProfile(
            homeDirectory: profileHome,
            sqliteDirectory: profileHome,
            logDirectory: logDirectory,
        )
    }
}

enum SpikeE2ELaunchMode: Equatable, Sendable {
    case disabled
    case enabled(SpikeE2EConfiguration)
    case invalid(SpikeE2EConfigurationError)
}

enum SpikeE2EConfigurationError: String, Codable, Error, Sendable {
    case invalidEnableFlag
    case invalidExecutablePath
    case invalidLogDirectoryPath
    case invalidTrustPromptFlag
    case invalidProfileHomePath
    case invalidReportPath
    case invalidRunIdentifier
    case invalidTimeout
    case invalidWorkingDirectoryPath
    case missingExecutablePath
    case missingLogDirectoryPath
    case missingTrustPromptFlag
    case missingProfileHomePath
    case missingReportPath
    case missingRunIdentifier
    case missingWorkingDirectoryPath
}

enum SpikeE2EEnvironment {
    static let enabledKey = "TERMINAL_COCKPIT_SPIKE_E2E_ENABLED"
    static let runIdentifierKey = "TERMINAL_COCKPIT_SPIKE_E2E_RUN_ID"
    static let executableKey = "TERMINAL_COCKPIT_SPIKE_E2E_CODEX_EXECUTABLE"
    static let profileHomeKey = "TERMINAL_COCKPIT_SPIKE_E2E_PROFILE_HOME"
    static let logDirectoryKey = "TERMINAL_COCKPIT_SPIKE_E2E_LOG_DIRECTORY"
    static let allowTrustPromptKey = "TERMINAL_COCKPIT_SPIKE_E2E_ALLOW_EPHEMERAL_TRUST"
    static let workingDirectoryKey = "TERMINAL_COCKPIT_SPIKE_E2E_WORKING_DIRECTORY"
    static let reportPathKey = "TERMINAL_COCKPIT_SPIKE_E2E_REPORT_PATH"
    static let timeoutKey = "TERMINAL_COCKPIT_SPIKE_E2E_TIMEOUT_SECONDS"

    static func parse(_ environment: [String: String]) -> SpikeE2ELaunchMode {
        guard let enabledValue = environment[enabledKey] else { return .disabled }
        switch enabledValue.lowercased() {
        case "0", "false":
            return .disabled
        case "1", "true":
            return parseEnabled(environment)
        default:
            return .invalid(.invalidEnableFlag)
        }
    }

    private static func parseEnabled(_ environment: [String: String]) -> SpikeE2ELaunchMode {
        do {
            return try .enabled(configuration(from: environment))
        } catch let error as SpikeE2EConfigurationError {
            return .invalid(error)
        } catch {
            return .invalid(.invalidEnableFlag)
        }
    }

    private static func configuration(from environment: [String: String]) throws -> SpikeE2EConfiguration {
        let paths = try paths(from: environment)
        return try SpikeE2EConfiguration(
            runIdentifier: requiredRunIdentifier(environment[runIdentifierKey]),
            codexExecutable: paths.executable,
            profileHome: paths.profileHome,
            logDirectory: paths.logDirectory,
            allowEphemeralTrustPrompt: requiredTrustPromptFlag(environment[allowTrustPromptKey]),
            workingDirectory: paths.workingDirectory,
            reportURL: paths.report,
            stageTimeoutSeconds: stageTimeoutSeconds(environment[timeoutKey]),
        )
    }

    static func requiredURL(
        _ value: String?,
        missing: SpikeE2EConfigurationError,
        invalid: SpikeE2EConfigurationError,
        directoryHint: URL.DirectoryHint,
    ) throws -> URL {
        guard let value, !value.isEmpty else { throw missing }
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        guard value.hasPrefix("/"),
              !value.contains("\0"),
              !value.contains("//"),
              !components.contains("."),
              !components.contains("..")
        else { throw invalid }
        return URL(filePath: value, directoryHint: directoryHint)
    }

    private static func requiredTrustPromptFlag(_ value: String?) throws -> Bool {
        guard let value else { throw SpikeE2EConfigurationError.missingTrustPromptFlag }
        guard value == "1" || value.lowercased() == "true" else {
            throw SpikeE2EConfigurationError.invalidTrustPromptFlag
        }
        return true
    }

    private static func stageTimeoutSeconds(_ value: String?) throws -> Int {
        guard let value else { return 60 }
        guard let seconds = Int(value), (5 ... 120).contains(seconds) else {
            throw SpikeE2EConfigurationError.invalidTimeout
        }
        return seconds
    }

    private static func requiredRunIdentifier(_ value: String?) throws -> UUID {
        guard let value else { throw SpikeE2EConfigurationError.missingRunIdentifier }
        guard let identifier = UUID(uuidString: value) else {
            throw SpikeE2EConfigurationError.invalidRunIdentifier
        }
        return identifier
    }
}
