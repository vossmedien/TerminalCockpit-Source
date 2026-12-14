import Foundation

public struct CodexRuntimeMetadata: Equatable, Sendable {
    public let version: String
    public let supportsAppServer: Bool
    public let supportsModelSelection: Bool
    public let supportsResume: Bool
    public let supportsWorkingDirectory: Bool
    public let executableIdentity: CodexExecutableIdentity?

    public init(
        version: String,
        supportsAppServer: Bool,
        supportsModelSelection: Bool,
        supportsResume: Bool,
        supportsWorkingDirectory: Bool,
        executableIdentity: CodexExecutableIdentity? = nil,
    ) {
        self.version = version
        self.supportsAppServer = supportsAppServer
        self.supportsModelSelection = supportsModelSelection
        self.supportsResume = supportsResume
        self.supportsWorkingDirectory = supportsWorkingDirectory
        self.executableIdentity = executableIdentity
    }
}

public struct CodexRuntimeInspector: Sendable {
    private let executor: any CodexProcessExecuting
    private let trustRequirement: CodexExecutableTrustRequirement
    private let signatureVerifier: any CodexCodeSignatureVerifying

    public init(
        executor: any CodexProcessExecuting = CodexProcessExecutor(),
        trustRequirement: CodexExecutableTrustRequirement = .officialOpenAIAppleSilicon,
    ) {
        self.executor = executor
        self.trustRequirement = trustRequirement
        signatureVerifier = SystemCodexCodeSignatureVerifier()
    }

    init(
        executor: any CodexProcessExecuting,
        trustRequirement: CodexExecutableTrustRequirement,
        signatureVerifier: any CodexCodeSignatureVerifying,
    ) {
        self.executor = executor
        self.trustRequirement = trustRequirement
        self.signatureVerifier = signatureVerifier
    }

    public func inspect(
        executableURL: URL,
        environment: [String: String],
    ) async throws -> CodexRuntimeMetadata {
        let executableIdentity: CodexExecutableIdentity? = if trustRequirement == .officialOpenAIAppleSilicon {
            try await CodexExecutableTrustVerifier(
                executor: executor,
                signatureVerifier: signatureVerifier,
            ).verify(executableURL)
        } else {
            nil
        }
        // Generous limits: at app start many sessions launch at once and a busy machine can take
        // several seconds for a process that normally answers instantly.
        async let versionOutput = executor.run(
            executable: executableURL,
            arguments: ["--version"],
            environment: environment,
            timeout: .seconds(30),
        )
        async let helpOutput = executor.run(
            executable: executableURL,
            arguments: ["--help"],
            environment: environment,
            timeout: .seconds(30),
        )
        let (versionResult, helpResult) = try await (versionOutput, helpOutput)
        try executableIdentity?.validate(executableURL)
        guard versionResult.status == 0, helpResult.status == 0,
              let rawVersion = String(data: versionResult.stdout, encoding: .utf8),
              let help = String(data: helpResult.stdout, encoding: .utf8)
        else { throw CodexRuntimeInspectionError.commandFailed }

        let version = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty else { throw CodexRuntimeInspectionError.missingVersion }
        return CodexRuntimeMetadata(
            version: version,
            supportsAppServer: help.contains("app-server"),
            supportsModelSelection: help.contains("--model") || help.contains("-m,"),
            supportsResume: help.contains("resume"),
            supportsWorkingDirectory: help.contains("--cd") || help.contains("-C,"),
            executableIdentity: executableIdentity,
        )
    }
}

public enum CodexRuntimeInspectionError: Error, Equatable, LocalizedError, Sendable {
    case commandFailed
    case missingVersion

    public var errorDescription: String? {
        switch self {
        case .commandFailed: String(
                localized: "Codex Version und Fähigkeiten konnten nicht gelesen werden.",
                bundle: .main,
            )
        case .missingVersion: String(localized: "Die Codex CLI hat keine Version gemeldet.", bundle: .main)
        }
    }
}
