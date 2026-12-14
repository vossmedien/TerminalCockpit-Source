import CodexAPI
import Foundation

public extension AppServerSessionSource {
    func pauseThreadForWorkReserve(threadID: String) async throws {
        try await pauseThreadForWorkReserve(threadID: threadID, authorize: {})
    }

    @discardableResult
    func pauseThreadForWorkReserve(
        threadID: String, authorize: @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try await authorize()
        let client = try await appServerConnection()
        var paused = false
        if let before = try await client.readGoal(threadID: threadID), before.status == .active {
            try await authorize()
            _ = try await client.setGoalStatus(threadID: threadID, status: .paused, origin: .automatic)
            guard let after = try await client.readGoal(threadID: threadID),
                  after.createdAt == before.createdAt, after.objective == before.objective,
                  after.status == .paused, after.tokenBudget == before.tokenBudget,
                  after.tokensUsed >= before.tokensUsed, after.timeUsedSeconds >= before.timeUsedSeconds
            else { throw CodexThreadTransferError.targetCannotReadThread }
            paused = true
        }
        try await authorize()
        _ = try await client.interruptActiveTurn(threadID: threadID)
        return paused
    }
}
