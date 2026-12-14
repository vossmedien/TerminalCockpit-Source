import CodexAPI
import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    /// A tile saved without a native thread (a provider or account change on a closed tile) opens a
    /// fresh native session in the same tile; only the start binds a thread again. Everything the
    /// switch itself did not touch — project, folder, permissions, memory, role — stays as saved.
    func freshCodexSessionLaunch(
        _ session: WorkspaceSession, directory: URL, permit: CockpitGlobalStopPermit,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)?,
        authorizeLaunch: (@MainActor @Sendable () async throws -> Void)?,
    ) async throws -> CodexSessionLaunch? {
        // Claude and OpenCode own their conversation start; a saved thread continues as before.
        guard session.threadID == nil, !session.isClaudeSession, !session.isOpenCodeSession else { return nil }
        guard let sessionCommands, let orchestrationConnector else { throw SessionCommandError.accountUnavailable }
        let authorize = resourceLaunchAuthorization(
            session.accountID, sessionID: session.id, projectID: session.projectID, permit: permit,
            additional: nil,
        )
        try authorize()
        let connection = try await resourceTerminalConnection(
            connector: orchestrationConnector, accountID: session.accountID, sessionID: session.id,
            projectID: session.projectID,
        )
        let isWorker = isWorkerTile(session.id)
        let launch = try await sessionCommands.startRemote(
            accountID: session.accountID, workingDirectory: directory,
            connection: compactingConnection(connection, sessionID: session.id, isWorker: isWorker),
            model: session.model == "Standardmodell" ? nil : session.model,
            reasoningEffort: session.reasoning == "Standard" ? nil : session.reasoning,
            permissions: codexLeadPermissions(session.id, requested: session.permissions),
            memory: session.memory, role: codexRole(session.id, directory: directory, isWorker: isWorker),
            authorize: {
                try await authorizeLaunch?()
                try await authorize()
            },
        )
        try authorize()
        guard stillWanted?(session) ?? true else { throw CancellationError() }
        return launch
    }
}
