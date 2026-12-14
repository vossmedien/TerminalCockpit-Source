import CockpitInboxFeature
import CodexAPI
import CryptoKit
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    /// Steering uses the same durable public port; its consumer alone may answer the native TUI.
    func queueGoalResumeForCoordinator(_ session: WorkspaceSession, action: OrchestratorAction) async throws -> String {
        let permit = try CockpitScopeStopLatch.shared.requireWorkAllowed(
            session: session.id, project: session.projectID,
        )
        try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
        try requireNotSuperseded(session) // TC#244
        guard !isGoalFreeRole(session.id) else { throw GoalFreeRoleRefusal() }
        guard !CockpitManualGoalPauses.holds(session), let thread = session.threadID,
              let commands = sessionCommands else { throw SessionInputNotWanted() }
        let binding = RuntimeSwitchSourceBinding(session)
        let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread)
        guard !Task.isCancelled, CockpitGlobalStopPolicy.shared.isCurrent(permit),
              orchestration?.state.settings.mode == .steer,
              allWorkspaceSessions.contains(where: { RuntimeSwitchSourceBinding($0) == binding }),
              !scopeStopped(session), !CockpitManualGoalPauses.holds(session) else { throw SessionInputNotWanted() }
        try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
        let request = try Self.goalResumeControlRequest(action, session: session, goal: goal)
        return try await queuedGoalResumeControlReceipt(session, request: request)
    }

    func queuedGoalResumeControlReceipt(
        _ session: WorkspaceSession, request: SessionReopenRequest,
    ) async throws -> String {
        let inbox = SessionReopenInbox(inbox: .standard, resumesGoal: true)
        let receipt = try await Task.detached(priority: .utility) { try inbox.submit(request) }.value
        let result = "\(session.project) · \(session.session): Resume \(request.id), \(receipt.phase.rawValue)."
        switch receipt.phase {
        case .queued, .opening:
            return result + " Native Bestätigung noch ausstehend."
        case .opened, .noOp:
            return result + " " + (receipt.detail ?? "Vorhandene Quittung erhalten.")
        case .refused, .unknown:
            throw NativeControlError(result + " " + (receipt.detail ?? "Nicht wiederholen; Original prüfen."))
        }
    }

    static func goalResumeControlRequest(
        _ action: OrchestratorAction, session: WorkspaceSession, goal: CodexThreadGoalSnapshot?,
    ) throws -> SessionReopenRequest {
        guard action.kind == .resumeGoal, let id = action.handoffID, UUID(uuidString: id) != nil else {
            throw NativeControlError("goal_fortsetzen braucht eine stabile UUID als handoff_id; bei Retry dieselbe ID.")
        }
        guard !session.isClaudeSession, let goal, let createdAt = goal.createdAt,
              [.active, .paused, .blocked, .usageLimited].contains(goal.state) else {
            throw NativeControlError("GOAL_CHANGED_OR_PROTECTED: kein gebundenes fortsetzbares Originalgoal.")
        }
        return try SessionReopenRequest(
            id: id, sessionID: session.id.rawValue.uuidString, accountID: session.accountID.rawValue.uuidString,
            expectedThreadID: session.threadID, expectedWorkingDirectory: session.path, origin: .app,
        ).resumingGoal(
            createdAt: createdAt,
            objectiveSHA256: SHA256.hash(data: Data(goal.objective.utf8)).map { String(format: "%02x", $0) }.joined(),
        )
    }

    /// Uses the existing durable session-action inbox and typing lock. It never creates a goal,
    /// releases a STOP latch, or turns an unclassified native pause into resume permission.
    func executeSessionGoalResume(
        _ session: WorkspaceSession, request: SessionReopenRequest, inbox: SessionReopenInbox,
    ) async throws {
        try requireNotSuperseded(session) // TC#244: a goal resume never continues a replaced delegation
        guard !session.isClaudeSession, !isGoalFreeRole(session.id), !scopeStopped(session),
              !CockpitManualGoalPauses.holds(session), request.repairDirectory == nil, !request.releaseSessionLatch,
              let thread = session.threadID, sessionCommands != nil else { throw SessionInputNotWanted() }
        if request.ownerHandback != nil, CockpitRunningSessionMemory.isOrchestrationPausedByUser {
            throw OwnerHandbackResumeWait(reason: "user paused orchestration")
        }
        if request.ownerHandback != nil, runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true {
            throw OwnerHandbackResumeWait(reason: "original runtime unavailable")
        }
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity,
              let input = runtime.lifecycle.userInputGeneration else { throw SessionInputNotWanted() }
        let bulk = CockpitBulkGoalResumeControl.authorizations[request.id]
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let binding = RuntimeSwitchSourceBinding(session)
        let scheduled = try await scheduledGoalResumeAuthorization(session, request: request, inbox: inbox)
        let authorize: @Sendable () async throws -> Void = { @MainActor in
            try await scheduled.authorize?()
            try await authorizeOwnerHandbackResume(request, target: session)
        }
        try await authorize()
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && CockpitGlobalStopPolicy.shared.isCurrent(permit) && scheduled.current()
                && (bulk?.current() ?? true)
                && (request.ownerHandback == nil || (!CockpitRunningSessionMemory.isOrchestrationPausedByUser
                        && (try? authorizeSessionReopen(request, target: session)) != nil))
                && !scopeStopped(session) && !CockpitManualGoalPauses.holds(session)
                && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
                && allWorkspaceSessions.contains { RuntimeSwitchSourceBinding($0) == binding }
                && runtimeStore.runtime(for: session.id) === runtime
                && runtime.accountID == session.accountID && runtime.threadID == thread
                && runtime.lifecycle.existingProcessIdentity == process
                && runtime.lifecycle.userInputGeneration == input
        }
        try await executeReadySessionGoalResume(
            session, request: request, inbox: inbox, current: current, authorize: authorize,
        )
    }

    private func executeReadySessionGoalResume(
        _ session: WorkspaceSession, request: SessionReopenRequest, inbox: SessionReopenInbox,
        current: @escaping @MainActor @Sendable () -> Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        guard let commands = sessionCommands, let thread = session.threadID else { throw SessionInputNotWanted() }
        guard let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread),
              Self.matchesResumeGoal(request, goal: goal),
              [.active, .paused, .blocked, .usageLimited].contains(goal.state), current()
        else { throw NativeControlError("GOAL_CHANGED_OR_PROTECTED: no resume authority.") }
        if request.ownerHandback != nil, ![.blocked, .active].contains(goal.state) {
            throw NativeControlError("OWNER_HANDBACK_GOAL_PROTECTED")
        }
        try CockpitBulkGoalResumeControl.authorizations[request.id]?.validate(goal)
        let activeTurn = try await commands.nativeTurnIsActive(accountID: session.accountID, threadID: thread)
        try await authorize()
        guard current() else { throw SessionInputNotWanted() }
        if goal.state == .active, activeTurn {
            try await confirmAlreadyActiveGoal(request, inbox: inbox)
            return
        }
        if request.ownerHandback != nil, goal.state == .active {
            try await confirmAlreadyActiveGoal(request, inbox: inbox, turnObserved: activeTurn)
            return
        }
        guard !activeTurn else { throw SessionGoalResumeInputFailure.nativeTurnActive }
        try await resumeAuthorizedSessionGoal(
            session, request: request, inbox: inbox, goal: goal, current: current, authorizeEffect: authorize,
        )
    }

    private func resumeAuthorizedSessionGoal(
        _ session: WorkspaceSession, request: SessionReopenRequest, inbox: SessionReopenInbox,
        goal: CodexThreadGoalSnapshot, current: @escaping @MainActor @Sendable () -> Bool,
        authorizeEffect: (@Sendable () async throws -> Void)?,
    ) async throws {
        let limited = goal.state == .usageLimited
        let controller = orchestration
        let source = usageController
        let reserveCurrent = SessionGoalResumeQuota.reserveBinding(accountID: session.accountID, controller: controller)
        let bound: @MainActor @Sendable () -> Bool = {
            current() && (!limited || (orchestration === controller && usageController === source && reserveCurrent()))
        }
        let direct = if limited, controller == nil {
            await SessionGoalResumeQuota.read(accountID: session.accountID, source: source, current: bound)
        } else {
            nil as SessionGoalResumeQuota?
        }
        let permitted = if direct != nil {
            true
        } else {
            await Self.quotaPermitsResume(goal, session: session, controller: controller)
        }
        guard permitted, bound() else { throw SessionInputNotWanted() }
        let quotaCurrent: @MainActor @Sendable () -> Bool = {
            bound() && (!limited || (controller?.availableQuotaPermitsGoalResume(accountID: session.accountID)
                    ?? direct?.isCurrent(source: usageController) ?? false))
        }
        let authorize = SessionGoalResumeQuota.authorizer(
            direct: direct, goal: goal, session: session, controller: controller,
            current: quotaCurrent, previous: authorizeEffect,
        )
        try await resumeSessionGoalAndConfirm(
            session, request: request, inbox: inbox, before: goal, current: quotaCurrent, authorizeEffect: authorize,
        )
    }

    static func quotaPermitsResume(
        _ goal: CodexThreadGoalSnapshot, session: WorkspaceSession, controller: OrchestrationController?,
    ) async -> Bool {
        await controller?.quotaPermitsGoalResume(
            accountID: session.accountID, requiresAvailableQuota: goal.state == .usageLimited,
        ) ?? (goal.state != .usageLimited)
    }

    private func resumeSessionGoalAndConfirm(
        _ session: WorkspaceSession, request: SessionReopenRequest, inbox: SessionReopenInbox,
        before goal: CodexThreadGoalSnapshot, current: @escaping @MainActor @Sendable () -> Bool,
        authorizeEffect: (@Sendable () async throws -> Void)?,
    ) async throws {
        try await authorizeEffect?()
        guard current(), let runtime = runtimeStore.runtime(for: session.id) else { throw SessionInputNotWanted() }
        do {
            guard current(), try await resumeOriginalGoalOnce(
                session, runtime: runtime, expectedGoal: goal, current: current, authorizeEffect: authorizeEffect,
                beforeInput: {
                    _ = try await Task.detached(priority: .utility) {
                        try inbox.transition(id: request.id, expected: .queued, to: .opening)
                    }.value
                },
            ) else { throw NativeControlError("RESUME_UNCONFIRMED: no repeated input; inspect the original runtime.") }
        } catch let unsent as SessionGoalResumeUnsent {
            if request.ownerHandback != nil, let reason = Self.ownerHandbackWaitReason(unsent) {
                try await Task.detached(priority: .utility) {
                    try inbox.deferOwnerHandback(id: request.id, reason: reason, provenUnsent: true)
                }.value
            } else {
                try await Self.refuseUnsentGoalResume(unsent, request: request, inbox: inbox)
            }
            throw unsent
        }
        try await confirmSessionGoalResume(
            session, request: request, inbox: inbox, before: goal, current: current, authorizeEffect: authorizeEffect,
        )
    }

    static func refuseUnsentGoalResume(
        _ failure: SessionGoalResumeUnsent, request: SessionReopenRequest, inbox: SessionReopenInbox,
    ) async throws {
        _ = try await Task.detached(priority: .utility) {
            let receipt = try inbox.status(id: request.id)
            guard [.queued, .opening].contains(receipt.phase) else { return receipt }
            return try inbox.transition(
                id: request.id, expected: receipt.phase, to: .refused, detail: failure.localizedDescription,
            )
        }.value
    }

    private func confirmAlreadyActiveGoal(
        _ request: SessionReopenRequest, inbox: SessionReopenInbox, turnObserved: Bool = true,
    ) async throws {
        _ = try await Task.detached(priority: .utility) {
            try inbox.transition(
                id: request.id, expected: .queued, to: .noOp,
                detail: "Same native Goal already active; nativeTurnObserved=\(turnObserved).",
            )
        }.value
    }

    private func confirmSessionGoalResume(
        _ session: WorkspaceSession, request: SessionReopenRequest, inbox: SessionReopenInbox,
        before goal: CodexThreadGoalSnapshot, current: @MainActor () -> Bool,
        authorizeEffect: (@Sendable () async throws -> Void)?,
    ) async throws {
        guard let thread = session.threadID, let commands = sessionCommands,
              let process = runtimeStore.runtime(for: session.id)?.lifecycle.existingProcessIdentity else {
            throw SessionInputNotWanted()
        }
        // Observe once after the native TUI has handled its answer; no repeated status writes.
        try await Task.sleep(for: .seconds(1))
        guard let after = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread),
              Self.matchesResumeGoal(request, goal: after), after.tokenBudget == goal.tokenBudget,
              after.state == .active, current() else { throw SessionInputNotWanted() }
        let turnObserved = try await commands.nativeTurnIsActive(accountID: session.accountID, threadID: thread)
        try await authorizeEffect?()
        guard current() else { throw SessionInputNotWanted() }
        _ = try await Task.detached(priority: .utility) {
            try inbox.transition(
                id: request.id, expected: .opening, to: .opened,
                runtimeIdentifier: "\(process.processIdentifier)-\(process.seconds).\(process.microseconds)",
                processID: process.processIdentifier, workingDirectory: session.path,
                detail: "Same native Goal active; TUI answered once; nativeTurnObserved=\(turnObserved).",
            )
        }.value
    }

    static func matchesResumeGoal(_ request: SessionReopenRequest, goal: CodexThreadGoalSnapshot) -> Bool {
        request.resumeGoalCreatedAt == goal.createdAt && goal.createdAt != nil
            && request.resumeGoalObjectiveSHA256 == SHA256.hash(data: Data(goal.objective.utf8))
            .map { String(format: "%02x", $0) }.joined()
            && (request.scheduledGoalResume.map { $0.originalTokenBudget == goal.tokenBudget } ?? true)
            && (request.ownerHandback.map { $0.originalTokenBudget == goal.tokenBudget } ?? true)
    }
}
