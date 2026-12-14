import CodexAPI
import CoreDomain
import PersistenceAPI

public extension SessionCommandCoordinator {
    /// History selection is separate from the account paying for the next native turn.
    func setHistoryCommanderProvider(
        _ provider: @escaping @Sendable (AccountID, AccountID) async throws -> any CodexSessionCommanding,
    ) {
        historyCommanderProvider = provider
    }

    func setHistoryBindings(_ references: [PersistedSessionReference]) throws {
        var bindings: [CodexThreadKey: AccountID] = [:]
        for reference in references {
            guard let threadID = reference.threadID else { continue }
            let key = CodexThreadKey(accountID: reference.accountID, threadID: threadID)
            let history = reference.effectiveHistoryAccountID
            guard bindings[key].map({ $0 == history }) ?? true else {
                throw SessionCommandError.accountUnavailable
            }
            bindings[key] = history
        }
        historyBindings.merge(bindings) { _, current in current }
    }

    func bindThreadHistory(accountID: AccountID, threadID: String, historyAccountID: AccountID) {
        historyBindings[.init(accountID: accountID, threadID: threadID)] = historyAccountID
    }

    func validateHistoryBinding(accountID: AccountID, historyAccountID: AccountID, threadID: String)
        async throws -> CodexAccountDescriptor {
        let source = try await historyCommander(accountID: accountID, historyAccountID: historyAccountID)
        guard try await !source.isTurnActive(threadID: threadID) else { throw SessionHandoffError.waitTimedOut }
        _ = try await source.readThreadGoal(threadID: threadID)
        return source.account
    }

    internal func historyAccountID(for accountID: AccountID, threadID: String) -> AccountID {
        historyBindings[.init(accountID: accountID, threadID: threadID)] ?? accountID
    }

    internal func threadCommander(accountID: AccountID, threadID: String) async throws -> any CodexSessionCommanding {
        let history = historyAccountID(for: accountID, threadID: threadID)
        guard history != accountID else { return try commander(for: accountID) }
        return try await historyCommander(accountID: accountID, historyAccountID: history)
    }

    internal func historyCommander(accountID: AccountID, historyAccountID: AccountID) async throws
        -> any CodexSessionCommanding {
        guard let historyCommanderProvider else { throw SessionCommandError.accountUnavailable }
        return try await historyCommanderProvider(accountID, historyAccountID)
    }
}
