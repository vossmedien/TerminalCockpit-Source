import CodexAppServerClient
import CodexRuntime
import CoreDomain
import OrchestrationFeature

/// A read lease on a client already attached to its original terminal backend.
/// Only the owning runtime can create this lease; validation never starts or reconnects it.
public struct CodexOriginalWorkConnection: Sendable {
    public let client: CodexAppServerClient
    public let sessionID: SessionID
    public let runtimeIdentifier: String
    public let validateBinding: @Sendable () async throws -> Void
}

extension CodexOrchestrationRuntime {
    func existingNativeWorkConnection(accountID: AccountID, threadID: String)
        async throws -> CodexOriginalWorkConnection? {
        let matches = attachedContexts.values.filter {
            $0.identity.accountID == accountID && $0.identity.threadID == threadID
        }
        guard matches.count == 1, let context = matches.first,
              let connection = connections[accountID], !isShutDown,
              connection.endpoint.runtimeIdentifier == context.identity.runtimeIdentifier,
              connection.profile.expectedProviderAccountID?.isEmpty == false else { return nil }
        let generation = lifecycleGeneration
        let process = await connection.server.observeExistingProcess()
        guard process.state == .observed, process.identity != nil,
              process.runtimeIdentifier == context.identity.runtimeIdentifier,
              originalWorkConnectionIsCurrent(connection, context: context, generation: generation) else { return nil }
        let validate: @Sendable () async throws -> Void = {
            try await self.validateOriginalWorkConnection(
                connection, context: context, generation: generation, process: process,
            )
        }
        return .init(
            client: connection.client, sessionID: context.identity.sessionID,
            runtimeIdentifier: context.identity.runtimeIdentifier,
            validateBinding: validate,
        )
    }

    private func validateOriginalWorkConnection(
        _ connection: OrchestrationConnection, context: OrchestrationSessionContext,
        generation: UInt64, process: CodexServerProcessObservation,
    ) async throws {
        let accountID = context.identity.accountID
        guard originalWorkConnectionIsCurrent(connection, context: context, generation: generation) else {
            throw OrchestrationError.notManaged
        }
        try await Self.verifyAccount(
            connection.client, expectedProviderAccountID: connection.profile.expectedProviderAccountID,
        )
        try await revalidateProfile(connection.profile, accountID: accountID, generation: generation)
        guard let threadID = context.identity.threadID else { throw OrchestrationError.notManaged }
        let thread = try await connection.client.readThread(id: threadID).thread
        guard thread.id == threadID, canonical(thread.cwd) == canonical(context.workingDirectory.path) else {
            throw OrchestrationError.notManaged
        }
        let currentProcess = await connection.server.observeExistingProcess()
        guard currentProcess == process,
              originalWorkConnectionIsCurrent(connection, context: context, generation: generation) else {
            throw OrchestrationError.notManaged
        }
    }

    private func originalWorkConnectionIsCurrent(
        _ connection: OrchestrationConnection, context: OrchestrationSessionContext, generation: UInt64,
    ) -> Bool {
        let accountID = context.identity.accountID
        return !isShutDown && lifecycleGeneration == generation
            && connections[accountID]?.client === connection.client
            && ownedServers[accountID]?.server === connection.server
            && attachedContexts[context.identity] == context
    }
}
