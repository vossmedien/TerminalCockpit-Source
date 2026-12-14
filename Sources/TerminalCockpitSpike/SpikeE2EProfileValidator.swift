import Darwin
import Foundation

struct SpikeE2EValidatedProfile: Equatable, Sendable {
    let profileHome: SpikeE2EFileIdentity
    let logDirectory: SpikeE2EFileIdentity
    let credentials: SpikeE2EFileIdentity
    let workingDirectory: SpikeE2EFileIdentity
    let reportDirectory: SpikeE2EFileIdentity
}

enum SpikeE2EProfileValidator {
    static func validate(
        _ configuration: SpikeE2EConfiguration,
        fileManager: FileManager = .default,
    ) throws -> SpikeE2EValidatedProfile {
        let reportDirectory = configuration.reportURL.deletingLastPathComponent()
        let expectedLogDirectory = configuration.profileHome
            .deletingLastPathComponent()
            .appending(path: "Logs", directoryHint: .isDirectory)
        try validatePathRelationships(
            configuration,
            reportDirectory: reportDirectory,
            expectedLogDirectory: expectedLogDirectory,
        )

        let profileIdentity = try SpikeE2EFileSecurity.requirePrivateDirectory(
            configuration.profileHome,
            fileManager: fileManager,
        )
        let logIdentity = try SpikeE2EFileSecurity.requirePrivateDirectory(
            configuration.logDirectory,
            fileManager: fileManager,
        )
        let workIdentity = try SpikeE2EFileSecurity.requirePrivateDirectory(
            configuration.workingDirectory,
            fileManager: fileManager,
        )
        let reportIdentity = try SpikeE2EFileSecurity.requirePrivateDirectory(
            reportDirectory,
            fileManager: fileManager,
        )
        guard try fileManager.contentsOfDirectory(atPath: configuration.workingDirectory.path).isEmpty else {
            throw SpikeE2EFailureCode.unsafeProfile
        }
        let credentialsIdentity = try validateCredentials(configuration.profileHome, fileManager: fileManager)

        return SpikeE2EValidatedProfile(
            profileHome: profileIdentity,
            logDirectory: logIdentity,
            credentials: credentialsIdentity,
            workingDirectory: workIdentity,
            reportDirectory: reportIdentity,
        )
    }

    static func revalidate(
        _ configuration: SpikeE2EConfiguration,
        expected: SpikeE2EValidatedProfile,
        fileManager: FileManager = .default,
    ) throws {
        guard try validate(configuration, fileManager: fileManager) == expected else {
            throw SpikeE2EFailureCode.unsafeProfile
        }
    }
}

private extension SpikeE2EProfileValidator {
    static func validatePathRelationships(
        _ configuration: SpikeE2EConfiguration,
        reportDirectory: URL,
        expectedLogDirectory: URL,
    ) throws {
        guard configuration.logDirectory == expectedLogDirectory,
              configuration.workingDirectory.deletingLastPathComponent() == reportDirectory,
              configuration.workingDirectory.lastPathComponent == configuration.expectedWorkingDirectoryName,
              configuration.reportURL.lastPathComponent == configuration.expectedReportName,
              !isDescendant(configuration.reportURL, of: configuration.profileHome),
              !isDescendant(configuration.reportURL, of: configuration.logDirectory),
              !SpikeE2EFileSecurity.pathEntryExists(configuration.reportURL)
        else {
            throw SpikeE2EFailureCode.unsafeProfile
        }
    }

    static func validateCredentials(
        _ profileHome: URL,
        fileManager: FileManager,
    ) throws -> SpikeE2EFileIdentity {
        let credentialsURL = profileHome.appending(path: "auth.json", directoryHint: .notDirectory)
        try SpikeE2EFileSecurity.requireCanonical(credentialsURL)
        let attributes = try fileManager.attributesOfItem(atPath: credentialsURL.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.ownerAccountID] as? NSNumber == NSNumber(value: getuid()),
              (attributes[.referenceCount] as? NSNumber)?.intValue == 1,
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber
        else {
            throw SpikeE2EFailureCode.unsafeProfile
        }
        return .init(device: device.uint64Value, inode: inode.uint64Value)
    }

    static func isDescendant(_ candidate: URL, of directory: URL) -> Bool {
        let directoryComponents = directory.pathComponents
        let candidateComponents = candidate.pathComponents
        return candidateComponents.count > directoryComponents.count
            && candidateComponents.prefix(directoryComponents.count).elementsEqual(directoryComponents)
    }
}
