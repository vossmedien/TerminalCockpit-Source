import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Darwin
import Foundation

@main
enum CodexProfileLoginProbeMain {
    static func main() async {
        do {
            let options = try LoginProbeOptions.parse()
            let reportDestination = try CodexPrivateReportDestination(url: options.outputURL)
            let evidence = try await collectEvidence(options: options)
            try reportDestination.writeJSON(evidence)
            print("LOGIN_COMPLETE=\(options.outputURL.path)")
        } catch {
            let failureCode = LoginProbeFailureSanitizer.code(for: error)
            FileHandle.standardError.write(Data("Login probe failed: \(failureCode)\n".utf8))
            Foundation.exit(EXIT_FAILURE)
        }
    }

    private static func collectEvidence(options: LoginProbeOptions) async throws -> LoginProbeEvidence {
        let profile = makeProfile(options: options)
        let runtime = try await inspectRuntime(options: options)
        let capabilities = try await CodexCapabilityDetector.detect(
            executableURL: options.codexURL,
            expectedExecutableIdentity: runtime.identity,
        )
        try requireLoginCapabilities(capabilities, options: options)
        let profileGuard = try LoginProbeProfileGuard.captureFreshRoot(options.profileRoot)
        try profile.prepare()
        try profileGuard.requireNoCredentials(in: profile)
        let profileDirectories = try LoginProbeProfileDirectoryIdentities.capture(profile)
        try profileGuard.validateRoot()
        try runtime.identity.validate(options.codexURL)
        let client = try await CodexAppServerClient.connect(
            executableURL: options.codexURL,
            profile: profile,
            clientInfo: .init(
                name: "terminal_cockpit_login_spike",
                title: "Terminal Cockpit Login Spike",
                version: "0.0.3",
            ),
            expectedExecutableIdentity: runtime.identity,
        )
        return try await authenticatedEvidence(
            client: client,
            options: options,
            profile: profile,
            profileGuard: profileGuard,
            profileDirectories: profileDirectories,
            runtime: runtime,
        )
    }

    private static func authenticatedEvidence(
        client: CodexAppServerClient,
        options: LoginProbeOptions,
        profile: CodexRuntimeProfile,
        profileGuard: LoginProbeProfileGuard,
        profileDirectories: LoginProbeProfileDirectoryIdentities,
        runtime: (metadata: CodexRuntimeMetadata, identity: CodexExecutableIdentity),
    ) async throws -> LoginProbeEvidence {
        do {
            let authentication = try await authenticate(client: client, timeout: options.timeout)
            try await LoginProbeLifecycleGuard.requireReaped(client.stop())
            let credentials = try profile.requirePrivateCredentials()
            try profileGuard.validateRoot()
            try profileDirectories.validate(profile)
            try runtime.identity.validate(options.codexURL)
            let evidence = LoginProbeEvidence.validated(
                cliVersion: runtime.metadata.version,
                authentication: authentication,
                credentials: credentials,
            )
            guard evidence.passed else { throw LoginProbeError.evidenceValidationFailed }
            return evidence
        } catch {
            try await LoginProbeLifecycleGuard.requireReaped(client.stop())
            throw error
        }
    }

    private static func makeProfile(options: LoginProbeOptions) -> CodexRuntimeProfile {
        let home = options.profileRoot.appending(path: "home", directoryHint: .isDirectory)
        return CodexRuntimeProfile(
            homeDirectory: home,
            sqliteDirectory: home,
            logDirectory: options.profileRoot.appending(path: "logs", directoryHint: .isDirectory),
        )
    }

    private static func inspectRuntime(
        options: LoginProbeOptions,
    ) async throws -> (metadata: CodexRuntimeMetadata, identity: CodexExecutableIdentity) {
        let metadata = try await CodexRuntimeInspector().inspect(
            executableURL: options.codexURL,
            environment: [:],
        )
        guard metadata.version == options.expectedCLIVersion else {
            throw LoginProbeError.unexpectedCLIVersion(
                expected: options.expectedCLIVersion,
                actual: metadata.version,
            )
        }
        guard metadata.supportsAppServer else { throw LoginProbeError.appServerUnavailable }
        guard let identity = metadata.executableIdentity else {
            throw LoginProbeError.missingExecutableIdentity
        }
        return (metadata, identity)
    }

    private static func authenticate(
        client: CodexAppServerClient,
        timeout: Duration,
    ) async throws -> LoginAuthenticationEvidence {
        guard try await client.readAccount().account == nil else {
            throw LoginProbeError.preauthenticatedProfile
        }
        let challenge = try await LoginProbeChallenge(client.startDeviceCodeLogin())
        print("LOGIN_URL=\(challenge.verificationURL.absoluteString)")
        print("USER_CODE=\(challenge.userCode)")
        guard let completed = await client.waitForAccountLogin(loginID: challenge.loginID, timeout: timeout) else {
            throw LoginProbeError.timedOut
        }
        guard completed.loginId == challenge.loginID else { throw LoginProbeError.loginCompletionMismatch }
        guard completed.success else { throw LoginProbeError.loginFailed }

        guard let account = try await client.readAccount().account else {
            throw LoginProbeError.accountMissing
        }
        guard !account.type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LoginProbeError.accountTypeMissing
        }
        return LoginAuthenticationEvidence(
            freshProfileAtStart: true,
            deviceCodeLoginStarted: true,
            deviceCodeLoginCompleted: true,
            accountTypePresent: true,
        )
    }

    private static func requireLoginCapabilities(
        _ report: CodexCapabilityReport,
        options: LoginProbeOptions,
    ) throws {
        let allStable = RequiredAppServerCapability.profileLoginRequirements.allSatisfy {
            report.availability(of: $0.requestMethod) == .stable
        }
        guard report.cliVersion == options.expectedCLIVersion,
              report.source == .generatedSchema,
              allStable
        else {
            throw LoginProbeError.capabilityContractUnavailable
        }
    }
}
