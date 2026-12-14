import CoreDomain

public extension SessionCommandCoordinator {
    /// Native settings operation, available while project work is held at an account reserve.
    func configureNativeThreadModel(
        accountID: AccountID,
        threadID: String,
        selection: SessionModelSelection,
    ) async throws {
        try await threadCommander(accountID: accountID, threadID: threadID).configureTransferredThread(
            threadID: threadID, model: selection.model, reasoningEffort: selection.reasoningEffort,
        )
    }
}
