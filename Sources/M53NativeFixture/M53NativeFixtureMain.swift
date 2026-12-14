import CoreDomain
import Foundation
import PersistenceAPI
import SQLitePersistenceAdapter

@main
enum M53NativeFixtureMain {
    static func main() async throws {
        let support = try supportURL()
        let fixture = FixtureRunner(support: support)
        let report = try await fixture.run()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileHandle.standardOutput.write(encoder.encode(report) + Data("\n".utf8))
    }
}

private struct FixtureRunner {
    let support: URL
    let accountID = AccountID(rawValue: stableUUID("53000000-0000-0000-0000-000000000001"))
    let ownerAccountID = AccountID(rawValue: stableUUID("53000000-0000-0000-0000-000000000002"))
    let projectID = ProjectID(rawValue: stableUUID("53000000-0000-0000-0000-000000000003"))
    let sessionID = SessionID(rawValue: stableUUID("53000000-0000-0000-0000-000000000004"))
    let timestamp = Date(timeIntervalSince1970: 1_700_000_000)

    func run() async throws -> Report {
        let projectRoot = support.appending(path: "Memory Project", directoryHint: .isDirectory)
            .standardizedFileURL.resolvingSymlinksInPath()
        let projectMemory = projectRoot.appending(path: ".codex/memories", directoryHint: .isDirectory)
        let privateMemory = support.appending(path: "Private Memory", directoryHint: .isDirectory)
            .standardizedFileURL.resolvingSymlinksInPath()
        try makePack(at: projectMemory, label: "project")
        try makePack(at: privateMemory, label: "private")
        let store = try SQLiteAppPersistence(databaseURL: support.appending(path: "cockpit.sqlite"))
        try await store.upsertAccountProfile(PersistedAccountProfile(
            id: accountID,
            alias: "Memory Session",
            createdAt: timestamp,
            updatedAt: timestamp,
        ))
        let memory = MemoryPackConfiguration(
            scope: .global,
            approvedRootPath: privateMemory.path,
            ownerAccountID: ownerAccountID,
        )
        try await store.replaceWorkspace(workspace(projectRoot: projectRoot, memory: memory))
        try Data("fixture crash marker\n".utf8).write(
            to: support.appending(path: "active-launch.marker"),
            options: .atomic,
        )
        return try await Report(
            schemaVersion: store.schemaVersion(),
            memoryScope: memory.scope.rawValue,
            crossesAccount: memory.crossesAccountBoundary(sessionAccountID: accountID),
            projectPackAvailable: FileManager.default.isReadableFile(
                atPath: projectMemory.appending(path: "MEMORY.md").path,
            ),
        )
    }

    func workspace(projectRoot: URL, memory: MemoryPackConfiguration) -> PersistedWorkspace {
        PersistedWorkspace(
            projects: [
                PersistedProject(
                    id: projectID,
                    name: "M5.3 Memory Runtime",
                    canonicalPath: projectRoot.path,
                ),
            ],
            sessions: [
                PersistedSessionReference(
                    id: sessionID,
                    projectID: projectID,
                    accountID: accountID,
                    threadID: "53000000-0000-0000-0000-000000000005",
                    name: "Private Memory Warning",
                    model: "Fixture model",
                    reasoning: "medium",
                    memory: memory,
                    updatedAt: timestamp,
                ),
            ],
        )
    }

    func makePack(at root: URL, label: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("Synthetic \(label) summary.\n".utf8).write(to: root.appending(path: "memory_summary.md"))
        try Data("Synthetic \(label) registry.\n".utf8).write(to: root.appending(path: "MEMORY.md"))
    }
}

private struct Report: Codable {
    let schemaVersion: Int
    let memoryScope: String
    let crossesAccount: Bool
    let projectPackAvailable: Bool
}

private func supportURL() throws -> URL {
    guard let path = ProcessInfo.processInfo.environment["TERMINAL_COCKPIT_APP_SUPPORT_PATH"], !path.isEmpty else {
        throw FixtureError.missingSupportPath
    }
    let url = URL(filePath: path, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func stableUUID(_ value: String) -> UUID {
    UUID(uuidString: value) ?? UUID()
}

private enum FixtureError: Error { case missingSupportPath }
