import CoreDomain

public extension SessionCommandCoordinator {
    /// Uses the existing account-bound native reader; no input, interruption or resume.
    func nativeTurnIsActive(accountID: AccountID, threadID: String) async throws -> Bool {
        try await threadCommander(accountID: accountID, threadID: threadID).isTurnActive(threadID: threadID)
    }
}
