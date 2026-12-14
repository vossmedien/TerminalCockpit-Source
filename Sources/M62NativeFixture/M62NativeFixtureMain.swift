import CoreDomain
import Foundation
import PersistenceAPI
import SQLitePersistenceAdapter

@main
enum M62NativeFixtureMain {
    static func main() async throws {
        let store = try await seedStore()
        let report = try await Report(schemaVersion: store.schemaVersion(), projectCount: 1, sessionCount: 2)
        let data = try JSONEncoder().encode(report) + Data([0x0A])
        FileHandle.standardOutput.write(data)
    }

    private static func seedStore() async throws -> SQLiteAppPersistence {
        let support = try supportURL()
        let accountID = AccountID(rawValue: stableUUID("62000000-0000-0000-0000-000000000001"))
        let projectID = ProjectID(rawValue: stableUUID("62000000-0000-0000-0000-000000000002"))
        let projectRoot = support.appending(path: "Workspace Project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        let store = try SQLiteAppPersistence(databaseURL: support.appending(path: "cockpit.sqlite"))
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try await store.replaceWorkspace(workspace(
            accountID: accountID,
            projectID: projectID,
            projectRoot: projectRoot,
            timestamp: timestamp,
        ))
        try await store.upsertAccountProfile(PersistedAccountProfile(
            id: accountID,
            alias: "Fixture Account",
            createdAt: timestamp,
            updatedAt: timestamp,
        ))
        return store
    }

    private static func workspace(
        accountID: AccountID,
        projectID: ProjectID,
        projectRoot: URL,
        timestamp: Date,
    ) -> PersistedWorkspace {
        PersistedWorkspace(
            projects: [
                PersistedProject(
                    id: projectID,
                    name: "Workspace Project",
                    canonicalPath: projectRoot.path,
                ),
            ],
            sessions: [
                session(
                    id: "62000000-0000-0000-0000-000000000003",
                    threadID: "62000000-0000-0000-0000-000000000004",
                    name: "Frontend",
                    projectID: projectID,
                    accountID: accountID,
                    permissions: .safeDefault,
                    updatedAt: timestamp,
                ),
                session(
                    id: "62000000-0000-0000-0000-000000000005",
                    threadID: "62000000-0000-0000-0000-000000000006",
                    name: "Backend",
                    projectID: projectID,
                    accountID: accountID,
                    permissions: .restrictiveFallback,
                    updatedAt: timestamp.addingTimeInterval(-1),
                ),
            ],
        )
    }
}

private func session(
    id: String,
    threadID: String,
    name: String,
    projectID: ProjectID,
    accountID: AccountID,
    permissions: SessionPermissionConfiguration,
    updatedAt: Date,
) -> PersistedSessionReference {
    PersistedSessionReference(
        id: SessionID(rawValue: stableUUID(id)),
        projectID: projectID,
        accountID: accountID,
        threadID: threadID,
        name: name,
        model: "gpt-5.6",
        reasoning: "high",
        permissions: permissions,
        updatedAt: updatedAt,
    )
}

private struct Report: Codable {
    let schemaVersion: Int
    let projectCount: Int
    let sessionCount: Int
}

private func supportURL() throws -> URL {
    let path = ProcessInfo.processInfo.environment["TERMINAL_COCKPIT_APP_SUPPORT_PATH"]
        ?? "/tmp/terminal-cockpit-m62-fixture"
    let url = URL(filePath: path, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func stableUUID(_ value: String) -> UUID {
    UUID(uuidString: value) ?? UUID()
}
