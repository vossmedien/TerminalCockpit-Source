import CodexAPI
import CodexAppServerAdapter
import CodexRuntime
import CoreDomain
import Foundation
import PersistenceAPI
import SQLitePersistenceAdapter

@main
enum M43NativeFixtureMain {
    static func main() async throws {
        let options = try NativeFixtureOptions.parse(Array(CommandLine.arguments.dropFirst()))
        let report = try await NativeFixtureRunner(options: options).run()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileHandle.standardOutput.write(encoder.encode(report) + Data("\n".utf8))
    }
}

private struct NativeFixtureOptions {
    enum Mode: String { case prepare, cleanup }

    let mode: Mode
    let codex: URL
    let appSupport: URL

    static func parse(_ arguments: [String]) throws -> Self {
        guard arguments.count == 6 else { throw NativeFixtureError.invalidArguments }
        let values = Dictionary(uniqueKeysWithValues: stride(from: 0, to: 6, by: 2).map {
            (arguments[$0], arguments[$0 + 1])
        })
        guard let modeValue = values["--mode"], let mode = Mode(rawValue: modeValue),
              let codex = values["--codex"], codex.hasPrefix("/"),
              let support = values["--app-support"], support.hasPrefix("/")
        else { throw NativeFixtureError.invalidArguments }
        return Self(mode: mode, codex: URL(filePath: codex), appSupport: URL(filePath: support))
    }
}

private struct NativeFixtureReport: Codable {
    let mode: String
    let sourceSelected: Bool
    let sourceArchived: Bool
    let handoffTargetsFound: Int
    let handoffTargetsArchived: Int
}

private struct NativeFixtureRunner {
    let options: NativeFixtureOptions
    private let sourceID = AccountID(rawValue: stableUUID("AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"))
    private let targetID = AccountID(rawValue: stableUUID("BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB"))

    func run() async throws -> NativeFixtureReport {
        switch options.mode {
        case .prepare: try await prepare()
        case .cleanup: try await cleanup()
        }
    }

    private func prepare() async throws -> NativeFixtureReport {
        let persistence = try store()
        try await persistAccounts(in: persistence)
        let source = makeSource(accountID: sourceID, alias: "Account A")
        defer { Task { await source.stop() } }
        let record = try await selectSource(in: source)
        try await persistence.replaceWorkspace(preparedWorkspace(record: record))
        return NativeFixtureReport(
            mode: "prepare",
            sourceSelected: true,
            sourceArchived: record.archived,
            handoffTargetsFound: 0,
            handoffTargetsArchived: 0,
        )
    }

    private func preparedWorkspace(record: CodexSessionRecord) -> PersistedWorkspace {
        let projectID = ProjectID(rawValue: stableUUID("CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"))
        return PersistedWorkspace(
            projects: [
                PersistedProject(
                    id: projectID,
                    name: URL(filePath: record.workingDirectory).lastPathComponent,
                    canonicalPath: record.workingDirectory,
                ),
            ],
            sessions: [
                PersistedSessionReference(
                    id: SessionID(rawValue: stableUUID("DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD")),
                    projectID: projectID,
                    accountID: sourceID,
                    threadID: record.threadID,
                    name: record.name ?? "M4.3 Quellsession",
                    updatedAt: record.updatedAt,
                ),
            ],
            windows: [
                PersistedWindowLayout(
                    id: stableUUID("EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE"),
                    sidebarMode: .compact,
                    selectedProjectID: projectID,
                    focusedSessionID: nil,
                    originX: 80,
                    originY: 80,
                    width: 1180,
                    height: 760,
                ),
            ],
        )
    }

    private func cleanup() async throws -> NativeFixtureReport {
        let workspace = try await store().loadWorkspace()
        let targets = workspace.sessions.filter(isFixtureHandoffTarget)
        let target = makeSource(accountID: targetID, alias: "Account B")
        var archived = 0
        for reference in targets {
            guard let threadID = reference.threadID else { continue }
            if await (try? target.archiveSession(threadID: threadID)) != nil {
                archived += 1
            }
        }
        await target.stop()
        return NativeFixtureReport(
            mode: "cleanup",
            sourceSelected: false,
            sourceArchived: false,
            handoffTargetsFound: targets.count,
            handoffTargetsArchived: archived,
        )
    }

    private func isFixtureHandoffTarget(_ reference: PersistedSessionReference) -> Bool {
        guard reference.accountID == targetID else { return false }
        return reference.handoffOrigin != nil || reference.name.hasSuffix("– Übergabe")
    }

    private func selectSource(in source: AppServerSessionSource) async throws -> CodexSessionRecord {
        for archived in [true, false] {
            let page = try await source.listSessions(cursor: nil, archived: archived, limit: 100)
            for record in page.sessions where FileManager.default.fileExists(atPath: record.workingDirectory) {
                let context = try await source.readHandoffContext(
                    threadID: record.threadID,
                    limits: CodexHandoffLimits(),
                )
                if !context.visibleHistory.isEmpty {
                    return record
                }
            }
        }
        throw NativeFixtureError.sourceMissing
    }

    private func persistAccounts(in persistence: SQLiteAppPersistence) async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await persistence.upsertAccountProfile(
            PersistedAccountProfile(id: sourceID, alias: "Account A", createdAt: date, updatedAt: date),
        )
        try await persistence.upsertAccountProfile(
            PersistedAccountProfile(id: targetID, alias: "Account B", createdAt: date, updatedAt: date),
        )
    }

    private func makeSource(accountID: AccountID, alias: String) -> AppServerSessionSource {
        let home = accountHome(accountID)
        return AppServerSessionSource(
            account: CodexAccountDescriptor(id: accountID, name: alias),
            executableURL: options.codex,
            profile: CodexRuntimeProfile(
                homeDirectory: home,
                sqliteDirectory: home,
                logDirectory: accountRoot(accountID).appending(path: "Logs"),
            ),
        )
    }

    private func store() throws -> SQLiteAppPersistence {
        try SQLiteAppPersistence(databaseURL: options.appSupport.appending(path: "cockpit.sqlite"))
    }

    private func accountHome(_ accountID: AccountID) -> URL {
        accountRoot(accountID).appending(path: "CodexHome")
    }

    private func accountRoot(_ accountID: AccountID) -> URL {
        options.appSupport.appending(path: "Accounts/\(accountID.rawValue.uuidString)")
    }
}

private enum NativeFixtureError: Error {
    case invalidArguments
    case sourceMissing
}

private func stableUUID(_ value: String) -> UUID {
    UUID(uuidString: value) ?? UUID()
}
