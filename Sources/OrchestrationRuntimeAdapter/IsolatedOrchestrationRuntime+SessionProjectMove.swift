import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

extension IsolatedOrchestrationRuntime: SessionProjectMoveRuntime {
    public func restoreProjectMoveSource(
        _ request: SessionProjectMoveRequest, proof: SessionProjectMoveProof, backendConfiguration: Data?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> SessionProjectMoveProof {
        let source = request.source
        let key = SessionKey(accountID: source.runtime.accountID, sessionID: source.sessionID)
        guard let runtime = sessions[key], proof.threadID == source.threadID,
              proof.workingDirectory == request.destination.workingDirectory else {
            throw SessionProjectMoveError.sourceChanged
        }
        try await runtime.requireProjectMoveProof(request, proof: proof)
        let reverse = SessionProjectMoveRequest(id: request.id, source: .init(
            sessionID: source.sessionID, projectID: request.destination.projectID,
            historyAccountID: source.historyAccountID, threadID: source.threadID,
            workingDirectory: request.destination.workingDirectory, runtime: source.runtime,
            permissions: source.permissions, memory: source.memory,
        ), destination: .init(
            projectID: source.projectID, projectPath: source.workingDirectory,
            workingDirectory: source.workingDirectory,
        ))
        return try await moveSessionProject(
            reverse, backendConfiguration: backendConfiguration,
            previousProof: proof, expectedGoalCreatedAt: proof.goalCreatedAt,
            requiresExistingGoal: proof.goalCreatedAt != nil, authorize: authorize,
        )
    }

    public func moveSessionProject(
        _ request: SessionProjectMoveRequest,
        backendConfiguration: Data?,
        previousProof: SessionProjectMoveProof?,
        expectedGoalCreatedAt: Int64?,
        requiresExistingGoal: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> SessionProjectMoveProof {
        try request.validate()
        guard request.source.runtime.provider == .codex else {
            throw SessionProjectMoveError.unsupportedProvider
        }
        let source = request.source
        let key = SessionKey(accountID: source.runtime.accountID, sessionID: source.sessionID)
        let threadKey = ThreadKey(accountID: source.historyAccountID, threadID: source.threadID)
        guard !stopped, attachedThreads[threadKey].map({ $0 == key }) ?? true,
              sessions[key] == nil || (historyAccounts[key] ?? key.accountID) == source.historyAccountID else {
            throw SessionProjectMoveError.sourceChanged
        }
        try await authorize()
        historyAccounts[key] = source.historyAccountID
        let runtime = try runtime(for: key)
        let proof = try await runtime.moveSessionProject(
            request, backendConfiguration: backendConfiguration, previousProof: previousProof,
            expectedGoalCreatedAt: expectedGoalCreatedAt,
            requiresExistingGoal: requiresExistingGoal,
            authorize: {
                try await self.requireProjectMoveRuntime(runtime, key: key, threadKey: threadKey, request: request)
                try await authorize()
            },
        )
        try requireProjectMoveRuntime(runtime, key: key, threadKey: threadKey, request: request)
        attachedThreads[threadKey] = key
        return proof
    }

    private func requireProjectMoveRuntime(
        _ runtime: CodexOrchestrationRuntime, key: SessionKey, threadKey: ThreadKey,
        request: SessionProjectMoveRequest,
    ) throws {
        guard !stopped, sessions[key] === runtime, historyAccounts[key] == request.source.historyAccountID,
              attachedThreads[threadKey].map({ $0 == key }) ?? true else {
            throw SessionProjectMoveError.sourceChanged
        }
    }
}

extension CodexOrchestrationRuntime {
    func requireProjectMoveProof(_ request: SessionProjectMoveRequest, proof: SessionProjectMoveProof) async throws {
        guard let connection = connections[request.source.runtime.accountID], !isShutDown,
              connection.endpoint.runtimeIdentifier == proof.runtimeIdentifier else {
            throw SessionProjectMoveError.sourceChanged
        }
        let goal = try await connection.client.readGoal(threadID: request.source.threadID)
        let current = try SessionProjectMoveNativeGoal.proof(
            request, runtimeIdentifier: connection.endpoint.runtimeIdentifier, goal: goal,
        )
        guard current == proof else { throw SessionProjectMoveError.sourceChanged }
    }

    func moveSessionProject(
        _ request: SessionProjectMoveRequest,
        backendConfiguration: Data?,
        previousProof: SessionProjectMoveProof?,
        expectedGoalCreatedAt: Int64?,
        requiresExistingGoal: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> SessionProjectMoveProof {
        let source = request.source
        let connection = try await connection(for: source.runtime.accountID)
        let generation = lifecycleGeneration
        let existing = attachedContexts.values.filter { $0.identity.sessionID == source.sessionID }
        guard existing.count <= 1, existing.first.map({
            $0.identity.accountID == source.runtime.accountID && $0.identity.threadID == source.threadID
                && $0.identity.projectID == source.projectID && $0.workingDirectory.path == source.workingDirectory
        }) ?? true else { throw SessionProjectMoveError.sourceChanged }
        let validate: @Sendable () async throws -> Void = {
            try await self.requireProjectMoveAuthorization(
                request, connection: connection, generation: generation, authorize: authorize,
            )
        }
        try await validate()
        try await validateAccountForResume(connection, accountID: source.runtime.accountID)
        let proof = try await SessionProjectMoveNativeOperation.execute(
            request, client: connection.client, runtimeIdentifier: connection.endpoint.runtimeIdentifier,
            configuration: Self.backendConfiguration(backendConfiguration),
            previousProof: previousProof,
            expectedGoalCreatedAt: expectedGoalCreatedAt,
            requiresExistingGoal: requiresExistingGoal,
            authorize: validate,
        )
        try await validateAccountForResume(connection, accountID: source.runtime.accountID)
        try await validate()
        if let context = existing.first {
            let moved = movedProjectContext(context, request: request)
            attachedContexts.removeValue(forKey: context.identity)
            attachedContexts[moved.identity] = moved
        }
        return proof
    }

    private func movedProjectContext(
        _ context: OrchestrationSessionContext, request: SessionProjectMoveRequest,
    ) -> OrchestrationSessionContext {
        OrchestrationSessionContext(
            identity: .init(
                accountID: context.identity.accountID, projectID: request.destination.projectID,
                sessionID: request.source.sessionID, threadID: request.source.threadID,
                runtimeIdentifier: context.identity.runtimeIdentifier,
            ), title: context.title, workingDirectory: URL(fileURLWithPath: request.destination.workingDirectory),
            model: context.model, permissions: context.permissions,
            backendConfiguration: context.backendConfiguration,
            instructionSources: context.instructionSources, usesTerminalInput: context.usesTerminalInput,
        )
    }

    /// Profile resolution may suspend. Renew caller, binding and STOP last, before the wire effect.
    func requireProjectMoveAuthorization(
        _ request: SessionProjectMoveRequest, connection: OrchestrationConnection, generation: UInt64,
        authorize: @Sendable () async throws -> Void,
    ) async throws {
        try await revalidateProfile(
            connection.profile, accountID: request.source.runtime.accountID, generation: generation,
        )
        guard projectMoveConnectionMatches(request, connection: connection, generation: generation) else {
            throw SessionProjectMoveError.sourceChanged
        }
        try await authorize()
    }

    private func projectMoveConnectionMatches(
        _ request: SessionProjectMoveRequest, connection: OrchestrationConnection, generation: UInt64,
    ) -> Bool {
        !isShutDown && lifecycleGeneration == generation
            && connections[request.source.runtime.accountID]?.client === connection.client
            && connections[request.source.runtime.accountID]?.profile == connection.profile
    }
}
