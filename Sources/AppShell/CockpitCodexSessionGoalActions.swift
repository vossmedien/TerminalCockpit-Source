import CodexAPI
import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    func applyCodexSessionGoal(
        _ action: SessionGoalAction, draft: String, snapshot: SessionGoalSnapshot, session: WorkspaceSession,
        stillWanted: @escaping @MainActor @Sendable () -> Bool,
    ) async throws {
        guard let commands = sessionCommands, let thread = session.threadID else { throw SessionInputNotWanted() }
        let authorize: @Sendable () async throws -> Void = {
            try await MainActor.run {
                guard stillWanted() else { throw SessionInputNotWanted() }
                if action != .pause {
                    _ = try CockpitScopeStopLatch.shared.requireWorkAllowed(
                        session: session.id,
                        project: session.projectID,
                    )
                    try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
                }
            }
        }
        switch action {
        case .pause:
            try await pauseCodexGoal(snapshot, session: session, authorize: authorize)
        case .resume:
            try await resumeCodexGoal(
                snapshot, session: session, commands: commands, threadID: thread,
                stillWanted: stillWanted, authorize: authorize,
            )
        case .formulate:
            try await createDraftSessionGoal(draft, snapshot: snapshot, session: session, stillWanted: stillWanted)
        case .inspect: return
        }
        await captureVisibleNativeGoals()
    }

    private func resumeCodexGoal(
        _ snapshot: SessionGoalSnapshot, session: WorkspaceSession,
        commands: SessionCommandCoordinator, threadID: String,
        stillWanted: @escaping @MainActor @Sendable () -> Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        guard let goal = snapshot.native else { throw SessionInputNotWanted() }
        var resumesThroughAppServer = false
        if let runtime = runtimeStore.runtime(for: session.id),
           SessionGoalResumeInput.usesRetainedTerminalWriter(
               lifecycleIsRunning: runtime.lifecycle.isRunning,
               hasRetainedProcess: runtime.lifecycle.existingProcessIdentity != nil,
           ) {
            try await CockpitTypingLock.run(session.id, until: Date().addingTimeInterval(60)) {
                try await resumeCodexGoalThroughRetainedTerminal(
                    session, runtime: runtime, goal: goal, stillWanted: stillWanted, authorize: authorize,
                )
                try await confirmRetainedGoalActive(
                    goal, session: session, commands: commands, threadID: threadID,
                    stillWanted: stillWanted,
                )
            }
        } else {
            resumesThroughAppServer = true
            guard try await commands.resumePausedThreadGoal(
                accountID: session.accountID, threadID: threadID, expectedGoal: goal,
                origin: .user, authorize: authorize,
            ) else { throw NativeControlError(String(localized: "Zielzustand nicht bestätigt", bundle: .main)) }
        }
        try await authorize()
        guard stillWanted() else { throw SessionInputNotWanted() }
        try CockpitManualGoalPauses.release(session, goal: goal)
        if resumesThroughAppServer {
            confirmGoalResumeWhenPrompted(session.id, stillWanted: { stillWanted() })
        }
    }

    private func confirmRetainedGoalActive(
        _ original: CodexThreadGoalSnapshot, session: WorkspaceSession,
        commands: SessionCommandCoordinator, threadID: String,
        stillWanted: @MainActor () -> Bool,
    ) async throws {
        for _ in 0 ..< 20 {
            guard stillWanted(), let current = try await commands.readThreadGoal(
                accountID: session.accountID, threadID: threadID,
            ), current.createdAt == original.createdAt, current.objective == original.objective,
            current.tokenBudget == original.tokenBudget else {
                throw SessionInputNotWanted()
            }
            if current.state == .active {
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw NativeControlError(String(localized: "Zielzustand nicht bestätigt", bundle: .main))
    }

    private func resumeCodexGoalThroughRetainedTerminal(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime, goal: CodexThreadGoalSnapshot,
        stillWanted: @escaping @MainActor @Sendable () -> Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        // The original CLI still owns the thread writer. Do not issue thread/goal/set through a
        // second app-server client; it fails with "already has an active writer".
        guard try await resumeOriginalGoalOnce(
            session, runtime: runtime, expectedGoal: goal,
            current: stillWanted, authorizeEffect: authorize,
        ) else {
            throw NativeControlError(String(
                localized: "Das ursprüngliche Terminal kann das Goal derzeit nicht sicher fortsetzen.",
                bundle: .main,
            ))
        }
    }

    private func pauseCodexGoal(
        _ snapshot: SessionGoalSnapshot, session: WorkspaceSession,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        guard [.active, .paused].contains(snapshot.state), let goal = snapshot.native, let thread = session.threadID,
              let commands = sessionCommands else { throw SessionInputNotWanted() }
        try CockpitManualGoalPauses.hold(session, goal: goal)
        guard try await commands.pauseActiveThreadGoal(
            accountID: session.accountID,
            threadID: thread,
            expectedGoal: goal,
            authorize: authorize,
        ) else {
            throw NativeControlError(String(localized: "Zielpause nicht bestätigt", bundle: .main))
        }
        try CockpitManualGoalPauses.confirm(session, goal: goal)
    }
}
