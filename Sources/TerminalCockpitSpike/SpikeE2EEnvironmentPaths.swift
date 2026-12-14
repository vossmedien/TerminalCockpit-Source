import Foundation

extension SpikeE2EEnvironment {
    struct Paths {
        let executable: URL
        let profileHome: URL
        let logDirectory: URL
        let workingDirectory: URL
        let report: URL
    }

    static func paths(from environment: [String: String]) throws -> Paths {
        try Paths(
            executable: requiredURL(
                environment[executableKey],
                missing: .missingExecutablePath,
                invalid: .invalidExecutablePath,
                directoryHint: .notDirectory,
            ),
            profileHome: requiredURL(
                environment[profileHomeKey],
                missing: .missingProfileHomePath,
                invalid: .invalidProfileHomePath,
                directoryHint: .isDirectory,
            ),
            logDirectory: requiredURL(
                environment[logDirectoryKey],
                missing: .missingLogDirectoryPath,
                invalid: .invalidLogDirectoryPath,
                directoryHint: .isDirectory,
            ),
            workingDirectory: requiredURL(
                environment[workingDirectoryKey],
                missing: .missingWorkingDirectoryPath,
                invalid: .invalidWorkingDirectoryPath,
                directoryHint: .isDirectory,
            ),
            report: requiredURL(
                environment[reportPathKey],
                missing: .missingReportPath,
                invalid: .invalidReportPath,
                directoryHint: .notDirectory,
            ),
        )
    }
}
