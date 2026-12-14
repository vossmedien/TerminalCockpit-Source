import Foundation

/// Runs bounded, account-scoped Codex session lifecycle commands without invoking a shell.
public struct CodexSessionLifecycleCommandRunner: Sendable {
    private let executableURL: URL
    private let profile: CodexRuntimeProfile
    private let executor: any CodexProcessExecuting
    private let runtimeInspector: CodexRuntimeInspector
    private let trustRequirement: CodexExecutableTrustRequirement

    public init(
        executableURL: URL,
        profile: CodexRuntimeProfile,
        executor: any CodexProcessExecuting = CodexProcessExecutor(),
    ) {
        self.init(
            executableURL: executableURL,
            profile: profile,
            executor: executor,
            trustRequirement: .officialOpenAIAppleSilicon,
        )
    }

    init(
        executableURL: URL,
        profile: CodexRuntimeProfile,
        executor: any CodexProcessExecuting,
        trustRequirement: CodexExecutableTrustRequirement,
    ) {
        self.executableURL = executableURL
        self.profile = profile
        self.executor = executor
        runtimeInspector = CodexRuntimeInspector(
            executor: executor,
            trustRequirement: trustRequirement,
        )
        self.trustRequirement = trustRequirement
    }

    public func unarchive(
        threadID: String,
        timeout: Duration = .seconds(30),
    ) async throws {
        guard let identifier = UUID(uuidString: threadID),
              identifier.uuidString.caseInsensitiveCompare(threadID) == .orderedSame
        else {
            throw CodexSessionLifecycleCommandError.invalidThreadID
        }

        do {
            try profile.validateForReadOnlyUse()
        } catch {
            throw CodexSessionLifecycleCommandError.unsafeProfile
        }

        let environment = profile.isolatedEnvironment()
        let executableIdentity = try await trustedExecutableIdentity(environment: environment)

        do {
            try executableIdentity.validate(executableURL)
        } catch {
            throw CodexSessionLifecycleCommandError.executableChanged
        }

        let output = try await executor.run(
            executable: executableURL,
            arguments: profile.arguments + ["unarchive", identifier.uuidString.lowercased()],
            environment: environment,
            timeout: timeout,
        )
        do {
            try executableIdentity.validate(executableURL)
        } catch {
            throw CodexSessionLifecycleCommandError.executableChanged
        }
        guard output.status == 0 else {
            throw CodexSessionLifecycleCommandError.commandFailed(status: output.status)
        }
    }

    private func trustedExecutableIdentity(
        environment: [String: String],
    ) async throws -> CodexExecutableIdentity {
        do {
            let metadata = try await runtimeInspector.inspect(
                executableURL: executableURL,
                environment: environment,
            )
            if let trustedIdentity = metadata.executableIdentity {
                return trustedIdentity
            }
            guard trustRequirement == .testFixture else {
                throw CodexSessionLifecycleCommandError.untrustedExecutable
            }
            return try CodexExecutableIdentity.capture(executableURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CodexSessionLifecycleCommandError {
            throw error
        } catch {
            throw CodexSessionLifecycleCommandError.untrustedExecutable
        }
    }
}

public enum CodexSessionLifecycleCommandError: Error, Equatable, LocalizedError, Sendable {
    case invalidThreadID
    case unsafeProfile
    case untrustedExecutable
    case executableChanged
    case commandFailed(status: Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidThreadID:
            String(localized: "Die Codex-Thread-ID ist keine gültige UUID.", bundle: .main)
        case .unsafeProfile:
            String(localized: "Das isolierte Accountprofil konnte nicht sicher geprüft werden.", bundle: .main)
        case .untrustedExecutable:
            String(localized: "Die Codex-CLI konnte nicht als vertrauenswürdig bestätigt werden.", bundle: .main)
        case .executableChanged:
            String(localized: "Die geprüfte Codex-CLI wurde während der Wiederherstellung ausgetauscht.", bundle: .main)
        case .commandFailed:
            String(
                localized: "Codex konnte die archivierte Session nicht wiederherstellen.",
                bundle: .main,
            )
        }
    }
}
