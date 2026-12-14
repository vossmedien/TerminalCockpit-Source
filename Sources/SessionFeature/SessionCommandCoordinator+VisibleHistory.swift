import CodexAPI
import CoreDomain

public extension SessionCommandCoordinator {
    /// Uses the same history-account binding as existing reads; never resumes the session.
    func readVisibleHistoryPage(
        accountID: AccountID, threadID: String, cursor: CodexVisibleHistoryCursor? = nil,
    ) async throws -> CodexVisibleHistoryPage {
        try await threadCommander(accountID: accountID, threadID: threadID)
            .readVisibleHistoryPage(threadID: threadID, cursor: cursor)
    }

    func waitForHandoffPreview(_ source: ProjectSessionReference) async throws {
        try await settleSourceTurn(
            threadID: source.threadID, commander: threadCommander(
                accountID: source.account.id,
                threadID: source.threadID,
            ),
            policy: .waitForCompletion, timeout: .seconds(300),
        )
    }

    func readSummaryContext(
        accountID: AccountID, threadID: String, limits: CodexHandoffLimits,
    ) async throws -> CodexHandoffContext {
        try await threadCommander(accountID: accountID, threadID: threadID).readHandoffContext(
            threadID: threadID,
            limits: limits,
        )
    }

    /// Reads native visible messages in the exact account, including a running turn. This does
    /// not wait for, interrupt, resume, archive or otherwise change the source thread.
    func readVisibleHistory(
        accountID: AccountID, threadID: String, limits: CodexHandoffLimits = .init(),
    ) async throws -> [CodexVisibleMessage] {
        try await threadCommander(accountID: accountID, threadID: threadID).readHandoffContext(
            threadID: threadID,
            limits: limits,
        ).visibleHistory
    }
}
