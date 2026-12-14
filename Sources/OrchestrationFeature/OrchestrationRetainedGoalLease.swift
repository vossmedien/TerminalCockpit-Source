import CodexAPI
import CoreDomain

/// An exact, already-running backend that can read or reactivate one original native Goal.
/// Acquiring the lease must never create an endpoint, resume a terminal, or replace a thread.
public struct OrchestrationRetainedGoalLease: Sendable {
    public let sessionID: SessionID
    public let accountID: AccountID
    public let historyAccountID: AccountID
    public let threadID: String
    public let runtimeIdentifier: String
    private let validation: @Sendable () async throws -> Void
    private let reader: @Sendable () async throws -> CodexThreadGoalSnapshot?
    private let reactivator: @Sendable (
        CodexThreadGoalSnapshot, @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool

    public init(
        sessionID: SessionID, accountID: AccountID, historyAccountID: AccountID, threadID: String,
        runtimeIdentifier: String, validateBinding: @escaping @Sendable () async throws -> Void,
        readGoal: @escaping @Sendable () async throws -> CodexThreadGoalSnapshot?,
        reactivate: @escaping @Sendable (
            CodexThreadGoalSnapshot, @escaping @Sendable () async throws -> Void,
        ) async throws -> Bool,
    ) {
        self.sessionID = sessionID
        self.accountID = accountID
        self.historyAccountID = historyAccountID
        self.threadID = threadID
        self.runtimeIdentifier = runtimeIdentifier
        validation = validateBinding
        reader = readGoal
        reactivator = reactivate
    }

    public func validateBinding() async throws {
        try await validation()
    }

    public func readGoal() async throws -> CodexThreadGoalSnapshot? {
        try await validateBinding()
        let goal = try await reader()
        try await validateBinding()
        return goal
    }

    /// The caller supplies current stop, reserve, quota and user-pause authorization immediately
    /// before the native status update. The lease then confirms the same original Goal is active.
    public func reactivate(
        expectedGoal: CodexThreadGoalSnapshot,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try await validateBinding()
        let resumed = try await reactivator(expectedGoal, authorize)
        try await validateBinding()
        return resumed
    }
}
