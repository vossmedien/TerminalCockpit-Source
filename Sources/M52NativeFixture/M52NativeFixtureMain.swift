import CoreDomain
import Foundation
import PersistenceAPI
import SQLitePersistenceAdapter

@main
enum M52NativeFixtureMain {
    static func main() async throws {
        let report = try await FixtureRunner(support: supportURL()).run()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileHandle.standardOutput.write(encoder.encode(report) + Data("\n".utf8))
    }
}

private struct FixtureRunner {
    let support: URL
    let accountID = AccountID(rawValue: stableUUID("52000000-0000-0000-0000-000000000001"))
    let projectID = ProjectID(rawValue: stableUUID("52000000-0000-0000-0000-000000000002"))
    let sessionID = SessionID(rawValue: stableUUID("52000000-0000-0000-0000-000000000003"))
    let timestamp = Date(timeIntervalSince1970: 1_700_000_000)

    func run() async throws -> Report {
        let store = try SQLiteAppPersistence(databaseURL: support.appending(path: "cockpit.sqlite"))
        try await store.upsertAccountProfile(
            PersistedAccountProfile(
                id: accountID,
                alias: "Permission Probe",
                createdAt: timestamp,
                updatedAt: timestamp,
            ),
        )
        let workspace = workspace()
        try await store.replaceWorkspace(workspace)
        try Data("fixture crash marker\n".utf8).write(
            to: support.appending(path: "active-launch.marker"),
            options: .atomic,
        )
        return try await Report(
            schemaVersion: store.schemaVersion(),
            projectSandbox: workspace.projects[0].defaultPermissions.sandboxMode.rawValue,
            sessionSandbox: workspace.sessions[0].permissions.sandboxMode.rawValue,
            sessionApproval: workspace.sessions[0].permissions.approvalPolicy.rawValue,
        )
    }

    func workspace() -> PersistedWorkspace {
        PersistedWorkspace(
            projects: [
                PersistedProject(
                    id: projectID,
                    name: "M5.2 Permission Runtime",
                    canonicalPath: FileManager.default.temporaryDirectory.path,
                    defaultPermissions: SessionPermissionConfiguration(
                        sandboxMode: .readOnly,
                        approvalPolicy: .untrusted,
                    ),
                ),
            ],
            sessions: [
                PersistedSessionReference(
                    id: sessionID,
                    projectID: projectID,
                    accountID: accountID,
                    threadID: "52000000-0000-0000-0000-000000000004",
                    name: "Permission Switch",
                    model: "Fixture model",
                    reasoning: "medium",
                    permissions: .safeDefault,
                    updatedAt: timestamp,
                ),
            ],
        )
    }
}

private struct Report: Codable {
    let schemaVersion: Int
    let projectSandbox: String
    let sessionSandbox: String
    let sessionApproval: String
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
