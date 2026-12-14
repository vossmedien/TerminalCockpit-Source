import Foundation
import SQLitePersistenceAdapter

@main
enum M81NativeFixtureMain {
    static func main() async throws {
        let started = ContinuousClock.now
        let supportURL = try M81FixtureFactory.supportURL()
        let store = try SQLiteAppPersistence(
            databaseURL: supportURL.appending(path: "cockpit.sqlite"),
        )
        let workspace = try M81FixtureFactory.workspace(supportURL: supportURL)
        try await store.replaceWorkspace(workspace)
        try await store.upsertAccountProfile(M81FixtureFactory.accountProfile)

        let report = try await M81FixtureReport(
            generatedAt: Date(),
            schemaVersion: store.schemaVersion(),
            projectCount: workspace.projects.count,
            sessionCount: workspace.sessions.count,
            seedMilliseconds: milliseconds(ContinuousClock.now - started),
            databaseBytes: fileBytes(supportURL.appending(path: "cockpit.sqlite")),
            supportPath: supportURL.path,
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileHandle.standardOutput.write(encoder.encode(report) + Data([0x0A]))
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return (Double(parts.seconds) + Double(parts.attoseconds) / 1e18) * 1000
    }

    private static func fileBytes(_ url: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.size] as? Int ?? 0
    }
}

private struct M81FixtureReport: Codable {
    let generatedAt: Date
    let schemaVersion: Int
    let projectCount: Int
    let sessionCount: Int
    let seedMilliseconds: Double
    let databaseBytes: Int
    let supportPath: String
}
