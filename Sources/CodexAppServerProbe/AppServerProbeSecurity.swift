import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Darwin
import Foundation

extension AppServerProbeRunner {
    struct ProfileSecurity: Sendable {
        let sourceCredentials: CodexCredentialsFileMetadata
        let targetCredentials: CodexCredentialsFileMetadata
        let sourceContainer: PrivateDirectoryIdentity
        let targetContainer: PrivateDirectoryIdentity
        let sourceHome: PrivateDirectoryIdentity
        let targetHome: PrivateDirectoryIdentity
        let sourceLogs: PrivateDirectoryIdentity
        let targetLogs: PrivateDirectoryIdentity
        let distinctHomes: Bool
    }

    struct RuntimeDirectorySecurity: Sendable {
        let profilesRoot: PrivateDirectoryIdentity
        let workingDirectory: WorkspaceDirectoryIdentity
    }

    struct PrivateDirectoryIdentity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64

        static func capture(_ url: URL) throws -> Self {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard CodexRuntimePaths.canonicalExistingURL(url)?.path == url.path,
                  attributes[.type] as? FileAttributeType == .typeDirectory,
                  attributes[.ownerAccountID] as? NSNumber == NSNumber(value: getuid()),
                  (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700,
                  let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber
            else {
                throw CodexAppServerError.invalidMessage("profile_home_identity_unavailable")
            }
            return Self(device: device.uint64Value, inode: inode.uint64Value)
        }
    }

    struct WorkspaceDirectoryIdentity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64

        static func capture(_ url: URL) throws -> Self {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard CodexRuntimePaths.canonicalExistingURL(url)?.path == url.path,
                  attributes[.type] as? FileAttributeType == .typeDirectory,
                  attributes[.ownerAccountID] as? NSNumber == NSNumber(value: getuid()),
                  let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber
            else {
                throw CodexAppServerError.invalidMessage("working_directory_identity_unavailable")
            }
            return Self(device: device.uint64Value, inode: inode.uint64Value)
        }
    }

    static func verifyRequiredCapabilities(
        _ report: CodexCapabilityReport,
        expectedCLIVersion: String,
    ) throws {
        guard report.cliVersion == expectedCLIVersion, report.source == .generatedSchema else {
            throw CodexAppServerError.invalidMessage("capability_contract_unavailable")
        }
        let unavailable = RequiredAppServerCapability.appServerProbeRequirements.filter {
            report.availability(of: $0.requestMethod) != .stable
        }
        guard unavailable.isEmpty else {
            throw CodexAppServerError.invalidMessage("required_capability_not_stable")
        }
    }

    static func verifyRuntime(options: ProbeOptions) async throws -> CodexExecutableIdentity {
        let runtime = try await CodexRuntimeInspector().inspect(
            executableURL: options.codexURL,
            environment: [:],
        )
        guard runtime.version == options.expectedCLIVersion,
              runtime.supportsAppServer,
              let executableIdentity = runtime.executableIdentity
        else {
            throw CodexAppServerError.invalidMessage("trusted_runtime_contract_failed")
        }
        return executableIdentity
    }

    static func validateProfiles(
        source: CodexRuntimeProfile,
        target: CodexRuntimeProfile,
    ) throws -> ProfileSecurity {
        let sourceCredentials = try source.requirePrivateCredentials()
        let targetCredentials = try target.requirePrivateCredentials()
        let sourceContainer = try PrivateDirectoryIdentity.capture(source.homeDirectory.deletingLastPathComponent())
        let targetContainer = try PrivateDirectoryIdentity.capture(target.homeDirectory.deletingLastPathComponent())
        let sourceHome = try PrivateDirectoryIdentity.capture(source.homeDirectory)
        let targetHome = try PrivateDirectoryIdentity.capture(target.homeDirectory)
        let sourceLogs = try PrivateDirectoryIdentity.capture(source.logDirectory)
        let targetLogs = try PrivateDirectoryIdentity.capture(target.logDirectory)
        guard source.homeDirectory.path != target.homeDirectory.path, sourceHome != targetHome else {
            throw CodexAppServerError.invalidMessage("profile_homes_not_distinct")
        }
        return ProfileSecurity(
            sourceCredentials: sourceCredentials,
            targetCredentials: targetCredentials,
            sourceContainer: sourceContainer,
            targetContainer: targetContainer,
            sourceHome: sourceHome,
            targetHome: targetHome,
            sourceLogs: sourceLogs,
            targetLogs: targetLogs,
            distinctHomes: true,
        )
    }

    static func revalidateProfiles(
        _ expected: ProfileSecurity,
        source: CodexRuntimeProfile,
        target: CodexRuntimeProfile,
    ) throws {
        guard try source.requirePrivateCredentials() == expected.sourceCredentials,
              try target.requirePrivateCredentials() == expected.targetCredentials,
              try PrivateDirectoryIdentity.capture(source.homeDirectory.deletingLastPathComponent())
              == expected.sourceContainer,
              try PrivateDirectoryIdentity.capture(target.homeDirectory.deletingLastPathComponent())
              == expected.targetContainer,
              try PrivateDirectoryIdentity.capture(source.homeDirectory) == expected.sourceHome,
              try PrivateDirectoryIdentity.capture(target.homeDirectory) == expected.targetHome,
              try PrivateDirectoryIdentity.capture(source.logDirectory) == expected.sourceLogs,
              try PrivateDirectoryIdentity.capture(target.logDirectory) == expected.targetLogs
        else {
            throw CodexAppServerError.invalidMessage("profile_security_identity_changed")
        }
    }

    static func validateRuntimeDirectories(
        profilesRoot: URL,
        workingDirectory: URL,
    ) throws -> RuntimeDirectorySecurity {
        try RuntimeDirectorySecurity(
            profilesRoot: PrivateDirectoryIdentity.capture(profilesRoot),
            workingDirectory: WorkspaceDirectoryIdentity.capture(workingDirectory),
        )
    }

    static func revalidateRuntimeDirectories(
        _ expected: RuntimeDirectorySecurity,
        profilesRoot: URL,
        workingDirectory: URL,
    ) throws {
        guard try PrivateDirectoryIdentity.capture(profilesRoot) == expected.profilesRoot,
              try WorkspaceDirectoryIdentity.capture(workingDirectory) == expected.workingDirectory
        else {
            throw CodexAppServerError.invalidMessage("runtime_directory_identity_changed")
        }
    }
}
