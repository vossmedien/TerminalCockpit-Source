import CodexAPI
import CoreDomain
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    func waitForGoalResumePrompt(
        _ session: WorkspaceSession,
        runtime: WorkspaceSessionRuntime,
        expectedGoal: CodexThreadGoalSnapshot,
        current: @MainActor () -> Bool,
        lease: OrchestrationRetainedGoalLease? = nil,
        authorizeEffect: (@Sendable () async throws -> Void)? = nil,
        beforeSend: (@MainActor () -> Void)? = nil,
    ) async throws -> Bool {
        guard let thread = session.threadID, lease != nil || sessionCommands != nil else { return false }
        let wasActive = runtime.lifecycle.isSurfaceActive
        runtime.lifecycle.setSurfaceActive(true)
        defer {
            if !wasActive, runtime.attachedOwnerID == nil {
                runtime.lifecycle.setSurfaceActive(false)
            }
        }
        for _ in 0 ..< 60 {
            guard current() else { throw SessionInputNotWanted() }
            if CodexScreenActivity.hasFailedEndpoint(runtime.lifecycle.liveScreenText) {
                return false
            }
            if runtime.lifecycle.showsLiveScreen,
               GoalResumePrompt.isAwaitingResumeConfirmation(runtime.lifecycle.liveScreenText) {
                return try await confirmRestartGoalPrompt(
                    session, runtime: runtime, expectedGoal: expectedGoal, threadID: thread,
                    current: current, lease: lease, authorizeEffect: authorizeEffect, beforeSend: beforeSend,
                )
            }
            try await Task.sleep(for: .seconds(1))
        }
        return false
    }

    private func confirmRestartGoalPrompt(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        expectedGoal: CodexThreadGoalSnapshot, threadID: String,
        current: @MainActor () -> Bool, lease: OrchestrationRetainedGoalLease?,
        authorizeEffect: (@Sendable () async throws -> Void)?,
        beforeSend: (@MainActor () -> Void)?,
    ) async throws -> Bool {
        let goal = try await restartGoal(accountID: session.accountID, threadID: threadID, lease: lease)
        guard goal == expectedGoal, current() else { throw SessionInputNotWanted() }
        if lease == nil, let commands = sessionCommands,
           try await commands.nativeTurnIsActive(accountID: session.accountID, threadID: threadID) {
            throw SessionInputNotWanted()
        }
        guard try await restartGoal(accountID: session.accountID, threadID: threadID, lease: lease) == goal,
              current() else { throw SessionInputNotWanted() }
        try await authorizeEffect?()
        guard current(), runtime.confirmGoalResumePrompt(beforeSend: beforeSend) else { return false }
        if expectedGoal.state == .blocked,
           try await !waitForBlockedGoalResumeReceipt(
               expectedGoal: expectedGoal, session: session, runtime: runtime,
               lease: lease, current: current,
           ) {
            return false
        }
        CockpitRunningSessionMemory.forgetActiveGoal(session.id.rawValue)
        CockpitRunningSessionMemory.forgetObservedActiveGoal(session.id.rawValue)
        return true
    }

    private func waitForBlockedGoalResumeReceipt(
        expectedGoal: CodexThreadGoalSnapshot, session: WorkspaceSession,
        runtime: WorkspaceSessionRuntime, lease: OrchestrationRetainedGoalLease?,
        current: @MainActor () -> Bool,
    ) async throws -> Bool {
        guard let thread = session.threadID else { return false }
        for _ in 0 ..< 20 {
            guard current(), let after = try await restartGoal(
                accountID: session.accountID, threadID: thread, lease: lease,
            ), current() else { throw SessionInputNotWanted() }
            if GoalResumePrompt.confirmsBlockedGoalResume(
                before: expectedGoal, after: after,
                promptStillVisible: GoalResumePrompt.isAwaitingResumeConfirmation(runtime.lifecycle.liveScreenText),
            ) {
                return true
            }
            if after.createdAt != expectedGoal.createdAt || after.objective != expectedGoal.objective
                || after.tokenBudget != expectedGoal.tokenBudget {
                return false
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    private func restartGoal(
        accountID: AccountID, threadID: String, lease: OrchestrationRetainedGoalLease?,
    ) async throws -> CodexThreadGoalSnapshot? {
        if let lease {
            guard lease.accountID == accountID, lease.threadID == threadID else {
                throw SessionInputNotWanted()
            }
            return try await lease.readGoal()
        }
        guard let sessionCommands else { throw SessionInputNotWanted() }
        return try await sessionCommands.readThreadGoal(accountID: accountID, threadID: threadID)
    }
}
