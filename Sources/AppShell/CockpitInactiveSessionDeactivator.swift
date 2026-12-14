import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

/// Inactivity stops resources, never closes a tile or changes its native Goal.
@MainActor
final class CockpitInactiveSessionDeactivator {
    static let shared = CockpitInactiveSessionDeactivator()
    static let enabledKey = "cockpit.sessions.deactivate-inactive"
    static var quietPeriod: TimeInterval {
        CockpitSessionSleepQuietPeriod.interval()
    }

    /// Read on every pass, so a changed setting applies without a restart. Worker closure pins its own 30 minutes.
    private let quietPeriod: @MainActor () -> TimeInterval
    private var quietSince: [SessionID: Date] = [:]
    private var quietIdentities: [SessionID: [String]] = [:]

    init(quietPeriod: @escaping @MainActor () -> TimeInterval = { CockpitInactiveSessionDeactivator.quietPeriod }) {
        self.quietPeriod = quietPeriod
    }

    func due(
        _ statuses: [SessionID: SessionStatus], confirmedIdle: Set<SessionID>,
        lastActivity: [SessionID: Date] = [:], selected: SessionID?,
        identities: [SessionID: [String]] = [:], awaitingCompletion: Set<SessionID> = [],
        completedAt: [SessionID: Date] = [:], quietPeriods: [SessionID: TimeInterval] = [:], now: Date = Date(),
    ) -> Set<SessionID> {
        let quietPeriod = quietPeriod()
        quietSince = quietSince.filter { id, _ in
            confirmedIdle.contains(id) && !awaitingCompletion.contains(id) && statuses[id].map(Self.isQuiet) == true
        }
        var result = Set<SessionID>()
        for (id, status) in statuses where confirmedIdle.contains(id) && !awaitingCompletion.contains(id)
            && Self.isQuiet(status) {
            let previous = quietIdentities[id] == identities[id] ? quietSince[id] : nil
            let since = max(
                previous ?? completedAt[id] ?? now,
                completedAt[id] ?? .distantPast,
                lastActivity[id] ?? .distantPast,
            )
            quietSince[id] = since
            if id != selected, now.timeIntervalSince(since) >= quietPeriods[id] ?? quietPeriod {
                result.insert(id)
            }
        }
        quietIdentities = identities
        return result
    }

    static func isQuiet(_ status: SessionStatus) -> Bool {
        switch status {
        case .ready, .done, .limited, .blocked, .outOfCredit, .paused: true
        default: false
        }
    }

    static func hasEndedNativeWork(
        _ work: CodexNativeWorkSnapshot?, session: WorkspaceSession, closureRole: ProjectLeadClosureRole?,
        runtimeIdentifier: String?, allowsCompletedGoal: Bool = true,
        requestedReadAt: Date, now: Date = Date(),
    ) -> Bool {
        // Stop effects require a new, bound read of the complete native work catalog.
        // Leads stay available until complete project duty evidence can authorize their release.
        guard closureRole == .nonLead, let work, let thread = session.threadID, let runtimeIdentifier,
              work.matches(
                  accountID: session.accountID, historyAccountID: session.effectiveHistoryAccountID, threadID: thread,
                  runtimeIdentifier: runtimeIdentifier,
              ), work.readStartedAt >= requestedReadAt else { return false }
        return (allowsCompletedGoal || work.goal?.state != .complete) && work.hasEndedWork(now: now)
    }

    static func leaseMatchesBackend(
        _ lease: NativeWorkReadLease, session: WorkspaceSession, backend: OrchestrationSessionIdentity,
    ) -> Bool {
        guard backend.sessionID == session.id, backend.accountID == session.accountID,
              backend.projectID == session.projectID, backend.threadID == session.threadID,
              !backend.runtimeIdentifier.isEmpty, backend.runtimeIdentifier != "unconnected",
              !backend.runtimeIdentifier.hasPrefix("codex-cli-") else { return false }
        return lease.sessionID == session.id && lease.accountID == session.accountID
            && lease.historyAccountID == session.effectiveHistoryAccountID && lease.threadID == session.threadID
            && lease.runtimeIdentifier == backend.runtimeIdentifier
    }
}

extension CockpitRootView {
    func deactivateInactiveTiles() async {
        await reconcileStaleResourceStarts()
        await settleUnknownSleeps()
        wakeLeadsForNewProjectSessions()
        await maintainResourceSleep()
    }

    /// Local preflight only: every stop caller must also await verifiedSessionIdle.
    func canDeactivateSession(
        _ session: WorkspaceSession, status: SessionStatus? = nil, holdingTypingLock: Bool = false,
        requiresRunningProcess: Bool = false, includesClaude: Bool = false,
    ) -> Bool {
        deactivationHold(
            session, status: status, holdingTypingLock: holdingTypingLock,
            requiresRunningProcess: requiresRunningProcess, includesClaude: includesClaude,
        ) == nil
    }

    /// The first condition `canDeactivateSession` refuses on, as a short log word; nil when it allows.
    /// A released worker's closed tile may stop too (`requiresVisibleTile` false): nobody looks at it.
    func deactivationHold(
        _ session: WorkspaceSession, status: SessionStatus? = nil, holdingTypingLock: Bool = false,
        requiresRunningProcess: Bool = false, includesClaude: Bool = false, requiresVisibleTile: Bool = true,
    ) -> String? {
        guard orchestration?.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id) == .nonLead
        else { return "lead" }
        guard includesClaude || !session.isClaudeSession else { return "claude" }
        guard !requiresVisibleTile || workspaceTiles.isVisible(session.id) else { return "tile closed" }
        guard let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle else { return "no runtime" }
        guard !requiresRunningProcess || lifecycle.isRunning else { return "not running" }
        return deactivationStateHold(
            session, status: status ?? sessionStatus(for: session), lifecycle: lifecycle,
            holdingTypingLock: holdingTypingLock, requiresRunningProcess: requiresRunningProcess,
        )
    }

    private func deactivationStateHold(
        _ session: WorkspaceSession, status: SessionStatus, lifecycle: TerminalLifecycleController,
        holdingTypingLock: Bool, requiresRunningProcess: Bool,
    ) -> String? {
        if status.mayBeBusy || status == .waiting || status == .failed {
            return "status busy, waiting or failed"
        }
        if requiresRunningProcess, !CockpitInactiveSessionDeactivator.isQuiet(status) {
            return "status not quiet"
        }
        if ClaudeInputBox.draft(in: lifecycle.liveInputScreenText) != nil {
            return "draft in input"
        }
        return pendingInputHold(session, holdingTypingLock: holdingTypingLock)
    }

    /// A tile with no running process: its status says nothing ("unavailable" counts as busy), so only
    /// the role and the input that would start it again apply.
    func detachedTileHold(_ session: WorkspaceSession, holdingTypingLock: Bool) -> String? {
        guard orchestration?.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id) == .nonLead
        else { return "lead" }
        return pendingInputHold(session, holdingTypingLock: holdingTypingLock)
    }

    private func pendingInputHold(_ session: WorkspaceSession, holdingTypingLock: Bool) -> String? {
        if waitsForUser(session.id) {
            return "waits for user"
        }
        if !holdingTypingLock, CockpitTypingLock.isHeld(session.id) {
            return "typing lock held"
        }
        if CockpitSessionInputs.isDeliveringGoal(session.id) {
            return "goal delivery"
        }
        if CockpitWorkerLinks.shared.inputs[session.id] != nil {
            return "worker input pending"
        }
        let reportedAt = CockpitWorkerLinks.shared.links[session.id]?.reportedAt
        let now = Date()
        let open = NativeInstructionJournal.shared.records.values.contains {
            $0.receipt.target.sessionID == session.id
                && CockpitFinishedWorkerClosure.deliveryHolds($0.receipt, reportedAt: reportedAt, now: now)
        }
        return open ? "instruction receipt open" : nil
    }

    /// Re-read the original native thread at the stop boundary; a failed read never means idle.
    func verifiedSessionIdle(
        _ session: WorkspaceSession, requireComplete: Bool = false, expectedGoalCreatedAt: Int64? = nil,
        expectedGoalObjective: String? = nil, allowsCompletedGoal: Bool = true,
        workerCompletion: ((CodexThreadGoalSnapshot) -> Bool)? = nil,
    ) async throws -> Bool {
        guard let commands = sessionCommands, let thread = session.threadID,
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              let backend = orchestration?.currentContext(forSession: session.id)?.identity else { return false }
        let pid = lifecycle.processIdentifier, frontend = codexCLIIdentifier(session.id)
        guard pid == nil || frontend != nil else { return false }
        let keystroke = lifecycle.lastUserKeystroke, requestedReadAt = Date()
        guard let lease = try await commands.nativeWorkReadLease(
            accountID: session.accountID, threadID: thread, sessionID: session.id,
        ), CockpitInactiveSessionDeactivator.leaseMatchesBackend(lease, session: session, backend: backend)
        else { return false }
        try await lease.validateBinding()
        let observation = try await commands.observeCLI(
            accountID: session.accountID, threadID: thread, nativeWorkLease: lease,
        )
        // Revalidate the captured backend at the effect, independently of the frontend PID/birth.
        try await lease.validateBinding()
        guard orchestration?.currentContext(forSession: session.id)?.identity == backend,
              codexCLIIdentifier(session.id) == frontend, workspaceSessions.contains(where: {
                  SessionGoalBinding(session).matches($0) && $0.effectiveHistoryAccountID == session
                      .effectiveHistoryAccountID
              }), runtimeStore.runtime(for: session.id)?.lifecycle === lifecycle,
              lifecycle.processIdentifier == pid, lifecycle.lastUserKeystroke == keystroke,
              CockpitInactiveSessionDeactivator.hasEndedNativeWork(
                  observation.nativeWork, session: session,
                  closureRole: orchestration?.projectLeadClosureRole(
                      projectID: session.projectID, sessionID: session.id,
                  ), runtimeIdentifier: lease.runtimeIdentifier,
                  allowsCompletedGoal: allowsCompletedGoal, requestedReadAt: requestedReadAt,
              ) else { return false }
        let goal = observation.nativeWork?.goal
        guard !requireComplete || hasCurrentNativeCompletion(
            goal, session: session, expectedGoalCreatedAt: expectedGoalCreatedAt,
            expectedGoalObjective: expectedGoalObjective, workerCompletion: workerCompletion,
        ),
            goal?.state != .active, !requireComplete || goal?.state == .complete,
            expectedGoalCreatedAt == nil || goal?.createdAt == expectedGoalCreatedAt,
            expectedGoalObjective == nil || goal?.objective == expectedGoalObjective,
            let waiting = observation.waiting, waiting.threadID == thread, waiting.hasTurnActivityEvidence,
            !observation.isWorking, waiting.pending == nil, waiting.pendingAsyncQuestions.isEmpty,
            !waitsForUser(session.id), !sessionStatus(for: session).mayBeBusy else { return false }
        return true
    }

    private func hasCurrentNativeCompletion(
        _ goal: CodexThreadGoalSnapshot?, session: WorkspaceSession,
        expectedGoalCreatedAt: Int64?, expectedGoalObjective: String?,
        workerCompletion: ((CodexThreadGoalSnapshot) -> Bool)?,
    ) -> Bool {
        guard let goal, let createdAt = goal.createdAt else { return false }
        if let workerCompletion {
            return expectedGoalCreatedAt == createdAt && expectedGoalObjective == goal.objective
                && goal.state == .complete && workerCompletion(goal)
        }
        return orchestration?.state.tasks.contains(where: {
            $0.source.nativeGoalCreatedAt == createdAt && $0.source.goal == goal.objective
                && CockpitCompletedSessionClosure.permits(
                    $0, session: session, link: CockpitWorkerLinks.shared.links[session.id],
                )
        }) == true
    }

    func waitsForUser(_ sessionID: SessionID) -> Bool {
        let attention = ClaudeActivityMonitor.shared.attention[sessionID]
        // A request in prose counts here though not as a question (TC#142): nothing closes a session
        // that may still wait for an answer.
        return attention?.dialog != nil || attention?.question != nil || ClaudeActivityMonitor.shared
            .asksInProse(sessionID)
            || questionCenter.all.contains { $0.sessionID == sessionID }
    }
}
