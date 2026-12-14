import CodexAPI
import CoreDomain
import Foundation

public extension SessionCommandCoordinator {
    func nativeHistoryExists(accountID: AccountID, workingDirectory: String) async throws -> Bool {
        guard let reader = try commander(for: accountID) as? any CodexNativeInputObserving else {
            throw CodexInstructionSourceError.runtimeUnavailable
        }
        return try await reader.nativeHistoryExists(workingDirectory: workingDirectory)
    }

    func nativeThreadIDs(
        accountID: AccountID, workingDirectory: String, createdIn window: ClosedRange<Date>,
    ) async throws -> [String] {
        guard let reader = try commander(for: accountID) as? any CodexNativeInputObserving else {
            throw CodexInstructionSourceError.runtimeUnavailable
        }
        return try await reader.nativeThreadIDs(workingDirectory: workingDirectory, createdIn: window)
    }

    func nativeTurnIDs(accountID: AccountID, threadID: String) async throws -> [String] {
        guard let reader = try await threadCommander(
            accountID: accountID,
            threadID: threadID,
        ) as? any CodexNativeInputObserving else {
            throw CodexInstructionSourceError.runtimeUnavailable
        }
        return try await reader.nativeTurnIDs(threadID: threadID)
    }

    func nativeTurnAcceptingInput(
        accountID: AccountID, threadID: String, text: String, since: Date, excludingTurnIDs: [String],
        nativeTargetTurnID: String?, clientUserMessageID: String?,
    ) async throws -> String? {
        guard let reader = try await threadCommander(
            accountID: accountID,
            threadID: threadID,
        ) as? any CodexNativeInputObserving else { return nil }
        return try await reader.nativeTurnAcceptingInput(
            threadID: threadID, text: text, since: since, excludingTurnIDs: excludingTurnIDs,
            nativeTargetTurnID: nativeTargetTurnID, clientUserMessageID: clientUserMessageID,
        )
    }

    func nativeTurnStartedAfter(
        accountID: AccountID, threadID: String, since: Date, excludingTurnIDs: [String],
    ) async throws -> String? {
        guard let reader = try await threadCommander(
            accountID: accountID,
            threadID: threadID,
        ) as? any CodexNativeInputObserving else { return nil }
        return try await reader.nativeTurnStartedAfter(
            threadID: threadID,
            since: since,
            excludingTurnIDs: excludingTurnIDs,
        )
    }
}
