import Foundation

/// Read-only native evidence used to reconcile terminal input without replaying it.
public protocol CodexNativeInputObserving: Sendable {
    /// Fresh native lookup including rollout repair; a cached or bounded first page cannot prove absence.
    func nativeHistoryExists(workingDirectory: String) async throws -> Bool
    /// Every native thread (archived included) with exactly this cwd created inside the window.
    func nativeThreadIDs(workingDirectory: String, createdIn window: ClosedRange<Date>) async throws -> [String]
    func nativeTurnIDs(threadID: String) async throws -> [String]
    func nativeTurnStartedAfter(threadID: String, since: Date, excludingTurnIDs: [String]) async throws -> String?
    func nativeTurnAcceptingInput(
        threadID: String, text: String, since: Date, excludingTurnIDs: [String], nativeTargetTurnID: String?,
        clientUserMessageID: String?,
    ) async throws -> String?
}

public extension CodexNativeInputObserving {
    func nativeHistoryExists(workingDirectory _: String) async throws -> Bool {
        throw CodexInstructionSourceError.runtimeUnavailable
    }

    func nativeThreadIDs(workingDirectory _: String, createdIn _: ClosedRange<Date>) async throws -> [String] {
        throw CodexInstructionSourceError.runtimeUnavailable
    }
}
