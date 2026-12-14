import Foundation

struct RuntimeProbeReport: Codable {
    let capturedAt: Date
    let executablePath: String
    let executableSource: String
    let version: String
    let supportsAppServer: Bool
    let supportsModelSelection: Bool
    let supportsResume: Bool
    let supportsWorkingDirectory: Bool
    let shellPath: String
    let environmentEntryCount: Int
    let initialEnvironmentMilliseconds: Double
    let cachedEnvironmentMilliseconds: Double
    let cacheReused: Bool
    let launchPlanValidated: Bool

    func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}
