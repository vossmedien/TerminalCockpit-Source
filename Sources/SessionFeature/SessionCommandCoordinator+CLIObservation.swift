import CodexAPI
import CoreDomain
import Foundation

/// Reads the existing CLI's conversation without resuming a thread or acquiring its writer.
public struct CodexCLIObservation: Sendable {
    public let history: CodexHandoffContext
    public let goal: CodexThreadGoalSnapshot?
    public let isWorking: Bool
    public let waiting: CodexNativeWaitingSnapshot?
    public let nativeWork: CodexNativeWorkSnapshot?
    public let capturedAt: Date
    public let goalReadStartedAt: Date

    public init(
        history: CodexHandoffContext, goal: CodexThreadGoalSnapshot?, isWorking: Bool,
        waiting: CodexNativeWaitingSnapshot? = nil,
        nativeWork: CodexNativeWorkSnapshot? = nil, capturedAt: Date = Date(),
        goalReadStartedAt: Date? = nil,
    ) {
        self.history = history
        self.goal = goal
        self.isWorking = isWorking
        self.waiting = waiting
        self.nativeWork = nativeWork
        self.capturedAt = capturedAt
        self.goalReadStartedAt = goalReadStartedAt ?? capturedAt
    }
}

public extension SessionCommandCoordinator {
    func observeCLI(
        accountID: AccountID, threadID: String, nativeWorkLease: NativeWorkReadLease? = nil,
    ) async throws -> CodexCLIObservation {
        let historyAccount = historyAccountID(for: accountID, threadID: threadID)
        let source = try await threadCommander(accountID: accountID, threadID: threadID)
        async let history = source.readHandoffContext(
            threadID: threadID, limits: .init(maximumMessages: 8, maximumCharacters: 8000),
        )
        let goalReadStartedAt = Date()
        async let goal = source.readThreadGoal(threadID: threadID)
        async let working = source.isTurnActive(threadID: threadID)
        async let waiting = nativeWaitingSnapshot(accountID: accountID, threadID: threadID)
        async let work = readNativeWork(
            source,
            accountID: accountID,
            historyAccountID: historyAccount,
            threadID: threadID,
            lease: nativeWorkLease,
        )
        let observation = try await CodexCLIObservation(
            history: history, goal: goal, isWorking: working, waiting: waiting, nativeWork: work,
            goalReadStartedAt: goalReadStartedAt,
        )
        guard historyAccountID(for: accountID, threadID: threadID) == historyAccount else {
            throw SessionCommandError.accountUnavailable
        }
        // A changed native Goal during concurrent reads invalidates the work evidence.
        return .init(
            history: observation.history, goal: observation.goal,
            isWorking: observation.isWorking || (observation.waiting?.threadID == threadID
                && observation.waiting?.activeTurnID != nil),
            waiting: observation.waiting,
            nativeWork: observation.nativeWork?.goalWasRead == true && observation.nativeWork?.goal == observation.goal
                ? observation.nativeWork : nil,
            capturedAt: observation.capturedAt, goalReadStartedAt: observation.goalReadStartedAt,
        )
    }

    private func readNativeWork(
        _ source: any CodexSessionCommanding, accountID: AccountID, historyAccountID: AccountID, threadID: String,
        lease suppliedLease: NativeWorkReadLease? = nil,
    ) async -> CodexNativeWorkSnapshot? {
        let revision = nativeWorkProviderRevision
        let result: CodexNativeWorkSnapshot? = if suppliedLease != nil || nativeWorkProvider != nil {
            await readOriginalNativeWork(
                suppliedLease, accountID: accountID, historyAccountID: historyAccountID, threadID: threadID,
            )
        } else {
            try? await (source as? any CodexNativeWorkObserving)?.nativeWorkSnapshot(
                accountID: accountID, historyAccountID: historyAccountID, threadID: threadID,
            )
        }
        guard revision == nativeWorkProviderRevision, let work = result,
              work.matches(accountID: accountID, historyAccountID: historyAccountID, threadID: threadID),
              work.runtimeIdentifier?.isEmpty == false, work.isFresh() else { return nil }
        return work
    }

    private func readOriginalNativeWork(
        _ suppliedLease: NativeWorkReadLease?, accountID: AccountID, historyAccountID: AccountID, threadID: String,
    ) async -> CodexNativeWorkSnapshot? {
        do {
            let lease: NativeWorkReadLease? = if let suppliedLease {
                suppliedLease
            } else {
                try await nativeWorkReadLease(accountID: accountID, threadID: threadID)
            }
            guard let lease, lease.accountID == accountID, lease.historyAccountID == historyAccountID,
                  lease.threadID == threadID else { return nil }
            return try await lease.snapshot()
        } catch { return nil }
    }

    /// The effect caller must compare its original binding again after this await.
    func observeNativeWork(accountID: AccountID, threadID: String) async throws -> CodexNativeWorkSnapshot? {
        let history = historyAccountID(for: accountID, threadID: threadID)
        let source = try await threadCommander(accountID: accountID, threadID: threadID)
        let work = await readNativeWork(source, accountID: accountID, historyAccountID: history, threadID: threadID)
        guard historyAccountID(for: accountID, threadID: threadID) == history else {
            throw SessionCommandError.accountUnavailable
        }
        return work
    }
}
