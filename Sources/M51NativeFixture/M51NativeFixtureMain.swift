import CodexAPI
import CodexAppServerAdapter
import CodexRuntime
import CoreDomain
import Foundation
import PersistenceAPI
import SQLitePersistenceAdapter

@main
enum M51NativeFixtureMain {
    static func main() async throws {
        let options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
        let report = try await Runner(options: options).run()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileHandle.standardOutput.write(encoder.encode(report) + Data("\n".utf8))
    }
}

private struct Options {
    enum Mode: String { case prepare, cleanup }
    let mode: Mode
    let codex: URL
    let appSupport: URL
    let project: URL

    static func parse(_ arguments: [String]) throws -> Self {
        guard arguments.count == 8 else { throw FixtureError.invalidArguments }
        let values = Dictionary(uniqueKeysWithValues: stride(from: 0, to: 8, by: 2).map {
            (arguments[$0], arguments[$0 + 1])
        })
        guard let rawMode = values["--mode"], let mode = Mode(rawValue: rawMode),
              let codex = values["--codex"], let support = values["--app-support"],
              let project = values["--project"]
        else { throw FixtureError.invalidArguments }
        return Self(
            mode: mode,
            codex: URL(filePath: codex),
            appSupport: URL(filePath: support),
            project: URL(filePath: project, directoryHint: .isDirectory),
        )
    }
}

private struct Report: Codable {
    let mode: String
    let threadCount: Int
    let archivedCount: Int
}

private struct Runner {
    let options: Options
    let accountID = AccountID(rawValue: stableUUID("51000000-0000-0000-0000-000000000001"))

    func run() async throws -> Report {
        switch options.mode {
        case .prepare: try await prepare()
        case .cleanup: try await cleanup()
        }
    }

    func prepare() async throws -> Report {
        let persistence = try store()
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try await persistence.upsertAccountProfile(
            PersistedAccountProfile(id: accountID, alias: "Model Probe", createdAt: timestamp, updatedAt: timestamp),
        )
        let source = try makeSource()
        let created = try await source.startSession(workingDirectory: options.project, model: nil)
        try await source.renameSession(threadID: created.threadID, name: "M5.1 Model Switch")
        try await persistence.replaceWorkspace(workspace(threadID: created.threadID))
        await source.stop()
        return Report(mode: "prepare", threadCount: 1, archivedCount: 0)
    }

    func cleanup() async throws -> Report {
        let sessions = try await store().loadWorkspace().sessions.filter { $0.accountID == accountID }
        let source = try makeSource()
        var archived = 0
        for session in sessions {
            guard let threadID = session.threadID else { continue }
            if await (try? source.archiveSession(threadID: threadID)) != nil {
                archived += 1
            }
        }
        await source.stop()
        return Report(mode: "cleanup", threadCount: sessions.count, archivedCount: archived)
    }

    func workspace(threadID: String) -> PersistedWorkspace {
        let projectID = ProjectID(rawValue: stableUUID("51000000-0000-0000-0000-000000000002"))
        return PersistedWorkspace(
            projects: [PersistedProject(id: projectID, name: "M5.1 Runtime", canonicalPath: options.project.path)],
            sessions: [
                PersistedSessionReference(
                    id: SessionID(rawValue: stableUUID("51000000-0000-0000-0000-000000000003")),
                    projectID: projectID,
                    accountID: accountID,
                    threadID: threadID,
                    name: "M5.1 Model Switch",
                    model: "removed-fixture-model",
                    reasoning: "obsolete",
                    updatedAt: Date(),
                ),
            ],
        )
    }

    func makeSource() throws -> AppServerSessionSource {
        let home = options.appSupport.appending(path: "Accounts/\(accountID.rawValue.uuidString)/CodexHome")
        let profile = CodexRuntimeProfile(
            homeDirectory: home,
            sqliteDirectory: home,
            logDirectory: options.appSupport.appending(path: "Logs"),
        )
        try profile.prepare()
        return AppServerSessionSource(
            account: CodexAccountDescriptor(id: accountID, name: "Model Probe"),
            executableURL: options.codex,
            profile: profile,
        )
    }

    func store() throws -> SQLiteAppPersistence {
        try SQLiteAppPersistence(databaseURL: options.appSupport.appending(path: "cockpit.sqlite"))
    }
}

private enum FixtureError: Error { case invalidArguments }

private func stableUUID(_ value: String) -> UUID {
    UUID(uuidString: value) ?? UUID()
}
