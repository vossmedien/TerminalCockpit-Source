import CodexAPI
import CoreDomain

public extension SessionCommandCoordinator {
    func resumePausedThreadGoal(
        accountID: AccountID, threadID: String, expectedGoal: CodexThreadGoalSnapshot,
        origin: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        let commander = try await threadCommander(accountID: accountID, threadID: threadID)
        try requireProjectWork(accountID: accountID)
        return try await commander.resumePausedThreadGoal(
            threadID: threadID, expectedGoal: expectedGoal, origin: origin,
        ) {
            try await self.requireProjectWork(accountID: accountID)
            try await authorize()
            try await self.requireProjectWork(accountID: accountID)
        }
    }

    func pauseActiveThreadGoal(
        accountID: AccountID, threadID: String, expectedGoal: CodexThreadGoalSnapshot,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        // Pausing does not start work and remains available when an account has no work reserve.
        try await threadCommander(accountID: accountID, threadID: threadID)
            .pauseActiveThreadGoal(threadID: threadID, expectedGoal: expectedGoal, authorize: authorize)
    }

    /// Ends the thread's goal as complete when a lead or the coordinator stops pursuing it;
    /// objective, accounting and history stay. Ending starts no work, so no work reserve is needed.
    func completeThreadGoal(accountID: AccountID, threadID: String) async throws {
        try await threadCommander(accountID: accountID, threadID: threadID)
            .setThreadGoalStatus(threadID: threadID, status: .complete)
    }

    func readThreadGoal(accountID: AccountID, threadID: String) async throws -> CodexThreadGoalSnapshot? {
        try await threadCommander(accountID: accountID, threadID: threadID).readThreadGoal(threadID: threadID)
    }

    /// Returns false for absent, completed, blocked or budget-limited goals.
    func resumePausedThreadGoal(
        accountID: AccountID, threadID: String, origin: CodexGoalMutationOrigin,
    ) async throws -> Bool {
        try requireProjectWork(accountID: accountID)
        return try await threadCommander(accountID: accountID, threadID: threadID)
            .resumePausedThreadGoal(threadID: threadID, origin: origin)
    }

    func resumePausedThreadGoal(
        accountID: AccountID, threadID: String, origin: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        let commander = try await threadCommander(accountID: accountID, threadID: threadID)
        try requireProjectWork(accountID: accountID)
        return try await commander.resumePausedThreadGoal(threadID: threadID, origin: origin) {
            try await self.requireProjectWork(accountID: accountID)
            try await authorize()
            try await self.requireProjectWork(accountID: accountID)
        }
    }
}
