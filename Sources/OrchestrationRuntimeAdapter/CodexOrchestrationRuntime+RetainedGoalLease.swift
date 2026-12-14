import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import CoreDomain
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    /// Uses only the connection already adopted from the retained server. This must never call
    /// `connection(for:)`: that path is allowed to create a fresh backend.
    public func existingRetainedGoalLease(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID, threadID: String,
    ) async throws -> OrchestrationRetainedGoalLease? {
        guard let terminal = try await existingTerminalConnection(accountID: accountID),
              let connection = connections[accountID], !isShutDown,
              terminal.runtimeIdentifier == connection.endpoint.runtimeIdentifier
        else { return nil }
        let generation = lifecycleGeneration
        let process = await connection.server.observeExistingProcess()
        guard process.state == .observed, process.identity != nil,
              process.runtimeIdentifier == terminal.runtimeIdentifier else { return nil }
        let thread = try await connection.client.readThread(id: threadID).thread
        guard thread.id == threadID else { return nil }
        let validate: @Sendable () async throws -> Void = {
            try await self.validateRetainedGoalLease(
                connection, threadID: threadID, originalWorkingDirectory: thread.cwd,
                runtimeIdentifier: terminal.runtimeIdentifier, generation: generation, process: process,
            )
        }
        return .init(
            sessionID: sessionID, accountID: accountID, historyAccountID: historyAccountID,
            threadID: threadID, runtimeIdentifier: terminal.runtimeIdentifier, validateBinding: validate,
            readGoal: {
                try await validate()
                let goal = try await connection.client.readGoal(threadID: threadID)
                guard goal?.threadId == threadID || goal == nil else {
                    throw OrchestrationError.notManaged
                }
                try await validate()
                return try Self.goalSnapshot(goal)
            },
            reactivate: { expected, authorize in
                try await Self.reactivateRetainedGoal(
                    client: connection.client, threadID: threadID, expected: expected,
                    validate: validate, authorize: authorize,
                )
            },
        )
    }

    private func validateRetainedGoalLease(
        _ connection: OrchestrationConnection, threadID: String, originalWorkingDirectory: String,
        runtimeIdentifier: String, generation: UInt64, process: CodexServerProcessObservation,
    ) async throws {
        let accountID = connection.profile.accountID
        guard !isShutDown, lifecycleGeneration == generation,
              connections[accountID]?.client === connection.client,
              ownedServers[accountID]?.server === connection.server,
              connection.endpoint.runtimeIdentifier == runtimeIdentifier else {
            throw OrchestrationError.notManaged
        }
        try await Self.verifyAccount(
            connection.client, expectedProviderAccountID: connection.profile.expectedProviderAccountID,
        )
        try await revalidateProfile(connection.profile, accountID: accountID, generation: generation)
        let thread = try await connection.client.readThread(id: threadID).thread
        guard thread.id == threadID,
              canonical(thread.cwd) == canonical(originalWorkingDirectory) else {
            throw OrchestrationError.notManaged
        }
        let currentProcess = await connection.server.observeExistingProcess()
        guard currentProcess == process, !isShutDown, lifecycleGeneration == generation,
              connections[accountID]?.client === connection.client,
              ownedServers[accountID]?.server === connection.server else {
            throw OrchestrationError.notManaged
        }
    }

    private static func goalSnapshot(_ goal: ThreadGoal?) throws -> CodexThreadGoalSnapshot? {
        guard let goal else { return nil }
        guard let state = CodexThreadGoalState(rawValue: goal.status.rawValue) else {
            throw OrchestrationError.notManaged
        }
        return .init(
            objective: goal.objective, state: state, tokenBudget: goal.tokenBudget, createdAt: goal.createdAt,
        )
    }

    private static func reactivateRetainedGoal(
        client: CodexAppServerClient, threadID: String, expected: CodexThreadGoalSnapshot,
        validate: @escaping @Sendable () async throws -> Void,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try await validate()
        guard let before = try await client.readGoal(threadID: threadID), sameGoal(before, expected: expected) else {
            throw OrchestrationError.notManaged
        }
        if before.status == .active {
            return true
        }
        guard before.status == .paused || before.status == .usageLimited else { return false }
        try await validate()
        guard let current = try await client.readGoal(threadID: threadID), sameGoal(current, expected: expected) else {
            throw OrchestrationError.notManaged
        }
        if current.status == .active {
            return true
        }
        guard current.status == .paused || current.status == .usageLimited else { return false }
        _ = try await client.setGoalStatus(
            threadID: threadID,
            status: .active,
            origin: .automatic,
            authorize: {
                try await validate()
                try await authorize()
                try await validate()
            },
        )
        let after = try await client.readGoal(threadID: threadID)
        try await validate()
        guard let after, sameGoal(after, expected: expected), after.status == .active else {
            throw OrchestrationError.notManaged
        }
        return true
    }

    private static func sameGoal(_ goal: ThreadGoal, expected: CodexThreadGoalSnapshot) -> Bool {
        goal.threadId.isEmpty == false && goal.createdAt == expected.createdAt
            && goal.objective == expected.objective && goal.tokenBudget == expected.tokenBudget
    }
}
