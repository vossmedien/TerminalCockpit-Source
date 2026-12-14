import CodexAPI
import CoreDomain
import Foundation

public extension SessionCommandCoordinator {
    func setWorkRestrictedAccounts(_ accounts: Set<AccountID>) {
        workRestrictedAccounts = accounts
    }

    /// Native control operations remain available even when model work is held back. True only when
    /// this call paused the thread's active goal.
    @discardableResult
    func pauseForWorkReserve(
        accountID: AccountID, threadID: String, authorize: @Sendable () async throws -> Void = {},
    ) async throws -> Bool {
        let commander = try await threadCommander(accountID: accountID, threadID: threadID)
        return try await commander.pauseThreadForWorkReserve(threadID: threadID, authorize: authorize)
    }
}

extension SessionCommandCoordinator {
    func requireProjectWork(accountID: AccountID) throws {
        guard !workRestrictedAccounts.contains(accountID) else { throw SessionCommandError.workReserveReached }
    }
}
