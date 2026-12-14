import AccountFeature
import CodexAPI
import CoreDomain
import Foundation
import SessionFeature
import TerminalAPI

struct M73FixtureRuntime {
    let accountManager: any AccountRuntimeManaging
    let sessionCatalog: SessionCatalog
    let sessionCommands: SessionCommandCoordinator

    static func make(supportPath: String) -> Self {
        let supportURL = URL(filePath: supportPath, directoryHint: .isDirectory)
        let accounts = FixtureAccountRuntimeManager(supportURL: supportURL)
        let archiveRecovery = FixtureArchiveRecoveryState(identities: FixtureIdentity.all)
        let catalog = SessionCatalog(sources: FixtureSessionSource.all(
            supportURL: supportURL,
            archiveRecovery: archiveRecovery,
        ))
        let commands = SessionCommandCoordinator(
            commanders: FixtureSessionCommander.all(
                supportURL: supportURL,
                archiveRecovery: archiveRecovery,
            ),
            launchPlanner: FixtureLaunchPlanner(),
        )
        return Self(
            accountManager: accounts,
            sessionCatalog: catalog,
            sessionCommands: commands,
        )
    }
}

private struct FixtureLaunchPlanner: CodexLaunchPlanning {
    func makePlan(
        for request: CodexLaunchRequest,
        forceEnvironmentRefresh _: Bool,
    ) async throws -> CodexLaunchPlan {
        let configuration = TerminalLaunchConfiguration(
            executable: URL(filePath: "/usr/bin/true"),
            arguments: request.arguments,
            workingDirectory: request.workingDirectory.standardizedFileURL.resolvingSymlinksInPath(),
            environment: request.environmentOverrides,
            scrollbackLines: request.scrollbackLines,
        )
        try configuration.validate()
        return CodexLaunchPlan(configuration: configuration)
    }
}

private actor FixtureSessionSource: CodexSessionSource {
    nonisolated let account: CodexAccountDescriptor
    private let identity: FixtureIdentity
    private let workingDirectory: String
    private let archiveRecovery: FixtureArchiveRecoveryState

    init(
        identity: FixtureIdentity,
        supportURL: URL,
        archiveRecovery: FixtureArchiveRecoveryState,
    ) {
        account = CodexAccountDescriptor(id: identity.id, name: identity.alias)
        self.identity = identity
        workingDirectory = supportURL
            .appending(path: "Controller Project", directoryHint: .isDirectory)
            .path
        self.archiveRecovery = archiveRecovery
    }

    static func all(
        supportURL: URL,
        archiveRecovery: FixtureArchiveRecoveryState,
    ) -> [any CodexSessionSource] {
        FixtureIdentity.all.map {
            FixtureSessionSource(
                identity: $0,
                supportURL: supportURL,
                archiveRecovery: archiveRecovery,
            )
        }
    }

    func listSessions(cursor: String?, archived: Bool, limit: Int) async throws -> CodexSessionPage {
        if cursor == nil {
            try await archiveRecovery.prepareCatalogPage(
                accountID: account.id,
                archived: archived,
            )
        }
        let presentations = await archiveRecovery.presentations(
            accountID: account.id,
            sessions: identity.sessions,
        )
        let available = presentations
            .filter { $0.archived == archived }
            .map {
                $0.session.record(
                    workingDirectory: workingDirectory,
                    archived: $0.archived,
                    preview: $0.preview,
                )
            }
        let offset = cursor.flatMap(Int.init) ?? 0
        let end = min(available.count, offset + limit)
        let page = offset < end ? Array(available[offset ..< end]) : []
        return CodexSessionPage(
            sessions: page,
            nextCursor: end < available.count ? String(end) : nil,
        )
    }
}

struct FixtureIdentity: Sendable {
    let id: AccountID
    let alias: String
    let rootName: String
    let sessions: [FixtureSession]

    static let all = [
        FixtureIdentity(
            id: AccountID(rawValue: fixtureUUID("62000000-0000-0000-0000-000000000001")),
            alias: "Privat – Testprofil",
            rootName: "profile-private",
            sessions: [
                FixtureSession(
                    threadID: "62000000-0000-0000-0000-000000000004",
                    name: "Finder-Steuerung",
                    preview: "Projektstatus prüfen und nächste Schritte zusammenfassen",
                    status: .idle,
                    branch: "main",
                    updatedAt: 300,
                ),
                FixtureSession(
                    threadID: "62000000-0000-0000-0000-000000000006",
                    name: "Xcode wartet",
                    preview: "Build-Warnungen analysieren",
                    status: .waitingOnUserInput,
                    branch: "feature/accessibility",
                    updatedAt: 200,
                ),
                FixtureSession(
                    threadID: FixtureArchiveRecoveryState.probeThreadID,
                    name: "Recovery – Katalog verzögert",
                    preview: "E2E-Recovery: archiviert · Wiederherstellungsbefehl 0×",
                    status: .idle,
                    branch: "fixture/archive-recovery",
                    updatedAt: 500,
                    initiallyArchived: true,
                ),
            ],
        ),
        FixtureIdentity(
            id: AccountID(rawValue: fixtureUUID("73000000-0000-0000-0000-000000000001")),
            alias: "Agentur – Testprofil",
            rootName: "profile-agency",
            sessions: [
                FixtureSession(
                    threadID: "73000000-0000-0000-0000-000000000002",
                    name: "Release-Notizen",
                    preview: "Release-Notizen für den Teststand vorbereiten",
                    status: .active,
                    branch: "release/1.0",
                    updatedAt: 400,
                ),
                FixtureSession(
                    threadID: FixtureArchiveRecoveryState.probeThreadID,
                    name: "Recovery – Account-Isolation",
                    preview: "Isolation: unverändert archiviert · Wiederherstellungsbefehl 0×",
                    status: .idle,
                    branch: "fixture/account-isolation",
                    updatedAt: 450,
                    initiallyArchived: true,
                ),
            ],
        ),
    ]
}

struct FixtureSession: Sendable {
    let threadID: String
    let name: String
    let preview: String
    let status: CodexSessionStatus
    let branch: String
    let updatedAt: TimeInterval
    var initiallyArchived = false

    func record(
        workingDirectory: String,
        archived: Bool? = nil,
        preview: String? = nil,
    ) -> CodexSessionRecord {
        CodexSessionRecord(
            threadID: threadID,
            workingDirectory: workingDirectory,
            name: name,
            preview: preview ?? self.preview,
            status: status,
            modelProvider: "openai",
            branch: branch,
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: updatedAt),
            archived: archived ?? initiallyArchived,
        )
    }
}

private func fixtureUUID(_ value: String) -> UUID {
    UUID(uuidString: value) ?? UUID()
}
