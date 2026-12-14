import CodexAPI
import CoreDomain

public extension SessionCommandCoordinator {
    func nativeTurnResult(
        accountID: AccountID, threadID: String, turnID: String,
    ) async throws -> CodexNativeTurnResult? {
        guard let reader = try await threadCommander(
            accountID: accountID,
            threadID: threadID,
        ) as? any CodexNativeTurnResultReading else { return nil }
        let result = try await reader.nativeTurnResult(threadID: threadID, turnID: turnID)
        guard result.threadID == threadID, result.turnID == turnID else {
            throw CodexInstructionSourceError.runtimeUnavailable
        }
        return result
    }
}
