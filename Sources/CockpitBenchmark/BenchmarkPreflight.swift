import CodexRuntime
import Foundation
import TerminalAPI

protocol BenchmarkRuntimeInspecting: Sendable {
    func inspect(executableURL: URL, environment: [String: String]) async throws -> CodexRuntimeMetadata
}

extension CodexRuntimeInspector: BenchmarkRuntimeInspecting {}

struct BenchmarkRuntimeContext: Sendable {
    let options: BenchmarkOptions
    let profile: CodexRuntimeProfile
    let profileIdentity: BenchmarkProfileIdentity
    let workingDirectoryIdentity: BenchmarkOwnedDirectoryIdentity
    let sourceRootIdentity: BenchmarkOwnedDirectoryIdentity
    let executableIdentity: CodexExecutableIdentity
    let environment: EnvironmentEvidence
    let benchmarkArtifact: BenchmarkArtifactIdentity
    let reportDestination: CodexPrivateReportDestination
    let executor: any CodexProcessExecuting
    let launchEnvironment: [String: String]

    func prepareLaunch(_ configuration: TerminalLaunchConfiguration) async throws
        -> PreparedTerminalLaunchConfiguration {
        let prepared = try await PreparedTerminalLaunchConfiguration.prepare(configuration)
        try await validateIdentities()
        return prepared
    }

    func validateAfterRun() async -> BenchmarkPostRunValidation {
        await BenchmarkPostRunValidation(
            profileIdentityStable: profileIsStable(),
            executableIdentityStable: executableIsStable(),
            benchmarkArtifactStable: benchmarkArtifactIsStable(),
            sourceBindingStable: sourceBindingIsStable(),
            workingDirectoryStable: workingDirectoryIsStable(),
        )
    }

    func write(_ report: some Encodable & Sendable) async throws {
        let destination = reportDestination
        try await Task.detached(priority: .utility) {
            try destination.writeJSON(report)
        }.value
    }
}

struct BenchmarkPostRunValidation: Equatable, Sendable {
    let profileIdentityStable: Bool
    let executableIdentityStable: Bool
    let benchmarkArtifactStable: Bool
    let sourceBindingStable: Bool
    let workingDirectoryStable: Bool
}

enum BenchmarkPreflight {
    static func run(
        options: BenchmarkOptions,
        inspector: any BenchmarkRuntimeInspecting = CodexRuntimeInspector(),
        executor: any CodexProcessExecuting = CodexProcessExecutor(),
    ) async throws -> BenchmarkRuntimeContext {
        try await Task.detached(priority: .userInitiated) {
            try BenchmarkPathValidator.validate(options)
            let profile = makeProfile(options: options)
            let profileIdentity = try BenchmarkProfileIdentity.capture(options: options, profile: profile)
            let workingIdentity = try BenchmarkOwnedDirectoryIdentity.capture(options.workingDirectory)
            let sourceIdentity = try BenchmarkOwnedDirectoryIdentity.capture(options.sourceRoot)
            let launchEnvironment = profile.isolatedEnvironment()
            let metadata = try await inspector.inspect(
                executableURL: options.codexURL,
                environment: launchEnvironment,
            )
            let executableIdentity = try trustedIdentity(metadata, options: options)
            let collection = try await EnvironmentCollector.collect(
                options: options,
                runtime: metadata,
                executor: executor,
            )
            guard collection.benchmarkArtifact.contentSHA256 == options.benchmarkSHA256 else {
                throw BenchmarkPreflightError.artifactMismatch
            }
            try validateEnvironment(collection.evidence)
            let destination = try CodexPrivateReportDestination(url: options.outputURL)
            return BenchmarkRuntimeContext(
                options: options,
                profile: profile,
                profileIdentity: profileIdentity,
                workingDirectoryIdentity: workingIdentity,
                sourceRootIdentity: sourceIdentity,
                executableIdentity: executableIdentity,
                environment: collection.evidence,
                benchmarkArtifact: collection.benchmarkArtifact,
                reportDestination: destination,
                executor: executor,
                launchEnvironment: launchEnvironment,
            )
        }.value
    }
}

private extension BenchmarkRuntimeContext {
    func validateIdentities() async throws {
        async let profile = captureProfileIdentity()
        async let executable: Void = validateExecutableIdentity()
        async let working = captureWorkingDirectoryIdentity()
        let values = try await (profile, executable, working)
        guard values.0 == profileIdentity, values.2 == workingDirectoryIdentity else {
            throw BenchmarkPreflightError.profileChanged
        }
    }

    func captureProfileIdentity() async throws -> BenchmarkProfileIdentity {
        let options = options
        let profile = profile
        return try await Task.detached(priority: .utility) {
            try BenchmarkProfileIdentity.capture(options: options, profile: profile)
        }.value
    }

    func validateExecutableIdentity() async throws {
        let identity = executableIdentity
        let executable = options.codexURL
        try await Task.detached(priority: .utility) {
            try identity.validate(executable)
        }.value
    }

    func captureWorkingDirectoryIdentity() async throws -> BenchmarkOwnedDirectoryIdentity {
        let url = options.workingDirectory
        return try await Task.detached(priority: .utility) {
            try BenchmarkOwnedDirectoryIdentity.capture(url)
        }.value
    }
}

private extension BenchmarkRuntimeContext {
    func profileIsStable() async -> Bool {
        await (try? captureProfileIdentity()) == profileIdentity
    }

    func executableIsStable() async -> Bool {
        do {
            try await validateExecutableIdentity()
            return true
        } catch {
            return false
        }
    }

    func benchmarkArtifactIsStable() async -> Bool {
        let initial = benchmarkArtifact
        return await Task.detached(priority: .utility) {
            do {
                return try BenchmarkArtifactIdentity.captureCurrent() == initial
            } catch {
                return false
            }
        }.value
    }

    func sourceBindingIsStable() async -> Bool {
        let options = options
        let executor = executor
        do {
            let source = try await Task.detached(priority: .utility) {
                try await EnvironmentCollector.sourceEvidence(options: options, executor: executor)
            }.value
            let sourceURL = options.sourceRoot
            let identity = try await Task.detached(priority: .utility) {
                try BenchmarkOwnedDirectoryIdentity.capture(sourceURL)
            }.value
            return source == environment.source && identity == sourceRootIdentity
        } catch {
            return false
        }
    }

    func workingDirectoryIsStable() async -> Bool {
        await (try? captureWorkingDirectoryIdentity()) == workingDirectoryIdentity
    }
}

private extension BenchmarkPreflight {
    static func trustedIdentity(
        _ metadata: CodexRuntimeMetadata,
        options: BenchmarkOptions,
    ) throws -> CodexExecutableIdentity {
        guard metadata.version == options.expectedCodexVersion else {
            throw BenchmarkPreflightError.versionMismatch
        }
        guard let executableIdentity = metadata.executableIdentity else {
            throw BenchmarkPreflightError.untrustedExecutable
        }
        return executableIdentity
    }

    static func makeProfile(options: BenchmarkOptions) -> CodexRuntimeProfile {
        let home = options.profileRoot.appending(path: "home", directoryHint: .isDirectory)
        return CodexRuntimeProfile(
            homeDirectory: home,
            sqliteDirectory: home,
            logDirectory: options.profileRoot.appending(path: "logs", directoryHint: .isDirectory),
        )
    }

    static func validateEnvironment(_ environment: EnvironmentEvidence) throws {
        guard environment.buildConfiguration == "release",
              environment.source.revisionMatched,
              environment.source.trackedTreeClean,
              environment.source.indexFlagsClean
        else {
            throw BenchmarkPreflightError.sourceBindingFailed
        }
    }
}

enum BenchmarkPreflightError: Error, Equatable {
    case artifactMismatch
    case profileChanged
    case pathOverlap
    case sourceBindingFailed
    case unsafePath
    case unsafeProfile
    case untrustedExecutable
    case versionMismatch
}
