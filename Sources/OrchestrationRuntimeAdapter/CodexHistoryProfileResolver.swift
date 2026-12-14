import CoreDomain
import OrchestrationFeature

actor CodexHistoryProfileResolver {
    typealias ProfileProvider = @Sendable (AccountID) async throws -> CodexOrchestrationProfile
    typealias HistoryProvider = @Sendable (AccountID, AccountID) async throws -> CodexOrchestrationProfile
    let provider: ProfileProvider
    let historyProvider: HistoryProvider?
    var coordinatorHistory: [AccountID: AccountID] = [:]

    init(provider: @escaping ProfileProvider, historyProvider: HistoryProvider?) {
        self.provider = provider
        self.historyProvider = historyProvider
    }

    func profile(accountID: AccountID, historyAccountID: AccountID) async throws -> CodexOrchestrationProfile {
        guard historyAccountID != accountID else { return try await provider(accountID) }
        guard let historyProvider else { throw OrchestrationError.unavailable }
        return try await historyProvider(accountID, historyAccountID)
    }

    func coordinatorProfile(accountID: AccountID) async throws -> CodexOrchestrationProfile {
        try await profile(accountID: accountID, historyAccountID: coordinatorHistory[accountID] ?? accountID)
    }

    func bindCoordinator(accountID: AccountID, historyAccountID: AccountID) async throws {
        try await bindCoordinator(accountID: accountID, historyAccountID: historyAccountID, authorize: {})
    }

    func bindCoordinator(
        accountID: AccountID, historyAccountID: AccountID, authorize: @Sendable () async throws -> Void,
    ) async throws {
        _ = try await profile(accountID: accountID, historyAccountID: historyAccountID)
        try await authorize()
        try Task.checkCancellation()
        coordinatorHistory[accountID] = historyAccountID
    }
}
