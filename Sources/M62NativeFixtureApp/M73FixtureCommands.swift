import CodexAPI
import Foundation

actor FixtureSessionCommander: CodexSessionCommanding {
    nonisolated let account: CodexAccountDescriptor
    nonisolated let runtime: CodexAccountRuntimeDescriptor
    private let archiveRecovery: FixtureArchiveRecoveryState

    init(
        identity: FixtureIdentity,
        supportURL: URL,
        archiveRecovery: FixtureArchiveRecoveryState,
    ) {
        account = CodexAccountDescriptor(id: identity.id, name: identity.alias)
        runtime = CodexAccountRuntimeDescriptor(
            environment: [
                "CODEX_HOME": supportURL
                    .appending(path: "\(identity.rootName)/home", directoryHint: .isDirectory)
                    .path,
            ],
            globalArguments: [],
        )
        self.archiveRecovery = archiveRecovery
    }

    static func all(
        supportURL: URL,
        archiveRecovery: FixtureArchiveRecoveryState,
    ) -> [any CodexSessionCommanding] {
        FixtureIdentity.all.map {
            FixtureSessionCommander(
                identity: $0,
                supportURL: supportURL,
                archiveRecovery: archiveRecovery,
            )
        }
    }

    func startSession(workingDirectory: URL, model: String?, developerInstructions _: String?) -> CodexCreatedSession {
        CodexCreatedSession(
            threadID: UUID().uuidString.lowercased(),
            name: "Neue Testsession",
            workingDirectory: workingDirectory,
            model: model ?? "gpt-5.6",
        )
    }

    func forkSession(
        threadID _: String,
        workingDirectory: URL,
        model: String?,
    ) -> CodexCreatedSession {
        CodexCreatedSession(
            threadID: UUID().uuidString.lowercased(),
            name: "Geforkte Testsession",
            workingDirectory: workingDirectory,
            model: model ?? "gpt-5.6",
        )
    }

    func instructionSources(threadID _: String, workingDirectory _: URL) -> [String] {
        []
    }

    func renameSession(threadID _: String, name _: String) {}

    func archiveSession(threadID _: String) {}

    func unarchiveSession(threadID: String) async throws {
        try await archiveRecovery.acceptUnarchive(
            accountID: account.id,
            threadID: threadID,
        )
    }

    func interruptActiveTurn(threadID _: String) -> Bool {
        false
    }

    func isTurnActive(threadID _: String) -> Bool {
        false
    }

    func readHandoffContext(
        threadID _: String,
        limits _: CodexHandoffLimits,
    ) -> CodexHandoffContext {
        CodexHandoffContext(
            visibleHistory: [
                CodexVisibleMessage(
                    role: .user,
                    text: "Prüfe den lokalen Accessibility-Teststand.",
                ),
                CodexVisibleMessage(
                    role: .assistant,
                    text: "Projekt, Kachel und Session sind getrennt dargestellt.",
                ),
            ],
            goal: "Accessibility-Journey ohne echte Accountdaten prüfen",
            lastPlan: "Session kontrolliert an das zweite Testprofil übergeben",
        )
    }

    func injectHandoff(threadID _: String, envelope _: CodexHandoffEnvelope) {}
}
