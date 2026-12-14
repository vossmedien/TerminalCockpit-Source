import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Foundation

extension AppServerProbeRunner {
    struct PreparedRun: Sendable {
        let executableIdentity: CodexExecutableIdentity
        let capabilities: CodexCapabilityReport
        let profileA: CodexRuntimeProfile
        let profileB: CodexRuntimeProfile
        let profileSecurity: ProfileSecurity
        let runtimeDirectories: RuntimeDirectorySecurity
    }

    static func prepareRun(options: ProbeOptions) async throws -> PreparedRun {
        let directories = try validateRuntimeDirectories(
            profilesRoot: options.profilesRoot,
            workingDirectory: options.workingDirectory,
        )
        let executableIdentity = try await verifyRuntime(options: options)
        let capabilities = try await CodexCapabilityDetector.detect(
            executableURL: options.codexURL,
            expectedExecutableIdentity: executableIdentity,
        )
        try verifyRequiredCapabilities(capabilities, expectedCLIVersion: options.expectedCLIVersion)
        try revalidateRuntimeDirectories(
            directories,
            profilesRoot: options.profilesRoot,
            workingDirectory: options.workingDirectory,
        )
        let profileA = ProfileProbe.profile(root: options.profilesRoot, name: "profile-a-cli")
        let profileB = ProfileProbe.profile(root: options.profilesRoot, name: "profile-b-cli")
        let profileSecurity = try validateProfiles(source: profileA, target: profileB)
        return PreparedRun(
            executableIdentity: executableIdentity,
            capabilities: capabilities,
            profileA: profileA,
            profileB: profileB,
            profileSecurity: profileSecurity,
            runtimeDirectories: directories,
        )
    }

    static func revalidateRun(_ prepared: PreparedRun, options: ProbeOptions) throws {
        try revalidateRuntimeDirectories(
            prepared.runtimeDirectories,
            profilesRoot: options.profilesRoot,
            workingDirectory: options.workingDirectory,
        )
        try revalidateProfiles(
            prepared.profileSecurity,
            source: prepared.profileA,
            target: prepared.profileB,
        )
        try prepared.executableIdentity.validate(options.codexURL)
    }
}
