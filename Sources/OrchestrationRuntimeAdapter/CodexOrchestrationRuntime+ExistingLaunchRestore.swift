import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    public func restoreExistingWorkerLaunch(
        proof: OrchestrationExistingLaunchProof, context: OrchestrationSessionContext,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationExistingLaunchProof? {
        guard Self.existingLaunchRestoreMatches(proof, context: context),
              let connection = connections[proof.accountID],
              persistenceScope == proof.accountID.rawValue.uuidString + "/" + proof.sessionID.rawValue.uuidString,
              evaluationThreads[proof.accountID] != proof.threadID,
              !attachedContexts.keys.contains(where: {
                  $0.accountID == proof.accountID && $0.threadID == proof.threadID && $0.sessionID != proof.sessionID
              })
        else { return nil }
        let generation = lifecycleGeneration
        let check: @Sendable () async throws -> Void = {
            try await self.requireExistingLaunchRestore(proof, connection: connection, generation: generation)
        }
        let authorizeRestore: @Sendable () async throws -> Void = {
            try await authorize(); try await check(); try await authorize()
        }
        try await authorizeRestore()
        // The normal producer's requested blob is never enough to manufacture original configuration proof.
        guard try await confirmsExistingCoordinationAttachment(context, connection: connection) else { return nil }
        try await authorizeRestore()
        let stored = try await connection.client.readThread(id: proof.threadID, includeTurns: false).thread
        try await authorizeRestore()
        guard stored.id == proof.threadID,
              ["idle", "active", "systemError"].contains(Self.statusString(stored.status) ?? "") else { return nil }
        // Reuse the normal loaded-writer path: no overrides, no unload, no cold connection resolver.
        let resumed = try await resumeThreadForAttachment(
            context, stored: stored, connection: connection, authorize: authorizeRestore,
        )
        try await authorizeRestore()
        guard try await confirmsExistingCoordinationAttachment(context, connection: connection) else {
            throw OrchestrationError.permissionChanged
        }
        try await authorizeRestore()
        let attached = Self.attachedContext(
            context, resumed: resumed, runtimeIdentifier: proof.runtimeIdentifier, configurationApplied: true,
        )
        attachedContexts[attached.identity] = attached
        return existingRestoredLaunchProof(proof, attached: attached, check: check)
    }

    static func existingLaunchRestoreMatches(
        _ proof: OrchestrationExistingLaunchProof, context: OrchestrationSessionContext,
    ) -> Bool {
        context.identity.accountID == proof.accountID && context.identity.sessionID == proof.sessionID
            && context.identity.threadID == proof.threadID && context.identity.runtimeIdentifier == proof
            .runtimeIdentifier
            && proof.historyAccountID == proof.accountID && proof.processID > 0
            && !proof.threadID.isEmpty && !proof.runtimeIdentifier.isEmpty
            && context.workingDirectory.standardizedFileURL.path
            == URL(fileURLWithPath: proof.workingDirectory).standardizedFileURL.path
            && context.model?.model == proof.model && proof.model != nil
            && context.model?.reasoningEffort == proof.reasoningEffort && proof.reasoningEffort != nil
            && context.nativeCoordinationConfiguration == nil && isNativeSessionConfiguration(context)
    }

    private func requireExistingLaunchRestore(
        _ proof: OrchestrationExistingLaunchProof, connection: OrchestrationConnection, generation: UInt64,
    ) async throws {
        try Task.checkCancellation()
        try await proof.validateBinding()
        let process = await connection.server.observeExistingProcess()
        guard !isShutDown, lifecycleGeneration == generation,
              connections[proof.accountID]?.client === connection.client,
              ownedServers[proof.accountID]?.server === connection.server,
              connection.endpoint.runtimeIdentifier == proof.runtimeIdentifier,
              process.state == .observed, process.runtimeIdentifier == proof.runtimeIdentifier,
              let identity = process.identity, identity.processIdentifier == proof.processID,
              Date(timeIntervalSince1970: Double(identity.seconds) + Double(identity.microseconds) / 1e6)
              == proof.processStartedAt else { throw OrchestrationError.stale }
    }

    private func existingRestoredLaunchProof(
        _ proof: OrchestrationExistingLaunchProof, attached: OrchestrationSessionContext,
        check: @escaping @Sendable () async throws -> Void,
    ) -> OrchestrationExistingLaunchProof {
        .init(
            accountID: proof.accountID, sessionID: proof.sessionID, historyAccountID: proof.historyAccountID,
            threadID: proof.threadID, runtimeIdentifier: proof.runtimeIdentifier,
            processID: proof.processID, processStartedAt: proof.processStartedAt,
            workingDirectory: attached.workingDirectory.path, model: attached.model?.model,
            reasoningEffort: attached.model?.reasoningEffort, permissions: attached.permissions,
            originalConfigurationConfirmed: attached.nativeCoordinationConfiguration != nil,
            validateBinding: {
                try await check()
                guard await self.existingRestoredContextIsCurrent(attached) else { throw OrchestrationError.stale }
            },
        )
    }

    private func existingRestoredContextIsCurrent(_ context: OrchestrationSessionContext) -> Bool {
        attachedContexts[context.identity] == context
    }
}
