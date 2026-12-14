import CodexAPI
import CodexRuntime
import Foundation

public struct CodexDoctorRunner: Sendable {
    private static let timeout = Duration.seconds(120)

    private let executableURL: URL
    private let profile: CodexRuntimeProfile
    private let executor: any CodexProcessExecuting
    private let decoder: CodexDoctorReportDecoder
    private let runtimeInspector: CodexRuntimeInspector
    private let trustRequirement: CodexExecutableTrustRequirement

    public init(
        executableURL: URL,
        profile: CodexRuntimeProfile,
    ) {
        let executor = CodexProcessExecutor()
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
        trustRequirement: CodexExecutableTrustRequirement = .testFixture,
    ) {
        self.executableURL = executableURL
        self.profile = profile
        self.executor = executor
        decoder = CodexDoctorReportDecoder()
        runtimeInspector = CodexRuntimeInspector(
            executor: executor,
            trustRequirement: trustRequirement,
        )
        self.trustRequirement = trustRequirement
    }

    public func run() async throws -> CodexDoctorReport {
        try validateProfile()
        let workspace = try createWorkspace()
        defer { workspace.remove() }

        var environment = profile.isolatedEnvironment()
        environment["TMPDIR"] = workspace.root.path
        let executableIdentity = try await inspectExecutable(environment: environment)
        try validateExecutableIdentity(executableIdentity)
        let output = try await executeDoctor(in: workspace, environment: environment)
        try validateExecutableIdentity(executableIdentity)

        guard output.status == 0 || output.status == 1 else {
            throw CodexDoctorFailure.unexpectedExit
        }
        return try decoder.decode(output)
    }
}

private extension CodexDoctorRunner {
    func validateProfile() throws {
        do {
            try profile.validateForReadOnlyUse()
        } catch {
            throw CodexDoctorFailure.unsafeProfile
        }
    }

    func createWorkspace() throws -> DoctorTemporaryWorkspace {
        do {
            return try DoctorTemporaryWorkspace.create()
        } catch {
            throw CodexDoctorFailure.unavailable
        }
    }

    func inspectExecutable(environment: [String: String]) async throws -> CodexExecutableIdentity {
        do {
            let metadata = try await runtimeInspector.inspect(
                executableURL: executableURL,
                environment: environment,
            )
            if let trustedIdentity = metadata.executableIdentity {
                return trustedIdentity
            }
            guard trustRequirement == .testFixture else { throw CodexDoctorFailure.unavailable }
            return try CodexExecutableIdentity.capture(executableURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as CodexDoctorFailure {
            throw failure
        } catch {
            throw CodexDoctorFailure.unavailable
        }
    }

    func validateExecutableIdentity(_ executableIdentity: CodexExecutableIdentity) throws {
        do {
            try executableIdentity.validate(executableURL)
        } catch {
            throw CodexDoctorFailure.executableChanged
        }
    }

    func executeDoctor(
        in workspace: DoctorTemporaryWorkspace,
        environment: [String: String],
    ) async throws -> CodexProcessOutput {
        do {
            return try await executor.run(
                executable: executableURL,
                arguments: profile.arguments(overridingLogDirectory: workspace.logDirectory) + [
                    "-C", workspace.workingDirectory.path,
                    "doctor", "--json",
                ],
                environment: environment,
                timeout: Self.timeout,
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CodexProcessError {
            switch error {
            case .outputTooLarge: throw CodexDoctorFailure.outputTooLarge
            case .timedOut: throw CodexDoctorFailure.timedOut
            }
        } catch {
            throw CodexDoctorFailure.unavailable
        }
    }
}
