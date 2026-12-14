import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature

extension CockpitRootView {
    /// The shared status of a session: main agent, subagents, background work, goal and problems.
    func sessionStatus(for session: WorkspaceSession) -> SessionStatus {
        SessionStatus.resolve(sessionSignals(for: session))
    }

    func sessionSignals(for session: WorkspaceSession) -> SessionStatus.Signals {
        sessionPresentationFacts().signals[session.id] ?? sessionSignals(
            for: session, goalStatus: nil, threadStatus: nil, completedTask: false,
            work: backgroundWork(for: session.id),
        )
    }

    /// At restore or, for a worker, since its worktree went (`CockpitRemovedWorktrees`); a reported one
    /// counts even while its idle CLI still runs there.
    private func workingDirectoryRemoved(_ session: WorkspaceSession) -> Bool {
        if CockpitRemovedWorktrees.reported.contains(session.id) || CockpitRemovedWorktrees.finishedAtRestore(
            session, link: CockpitWorkerLinks.shared.links[session.id],
        ) {
            return true
        }
        return (session.hasRemovedWorkingDirectory || CockpitRemovedWorktrees.removed.contains(session.id))
            && runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true
    }

    func sessionSignals(
        for session: WorkspaceSession, goalStatus: String?, threadStatus: String?,
        hasNativeStatusEvidence: Bool = false, hasActiveTurn: Bool? = nil, completedTask: Bool,
        work: SessionBackgroundWork?, decisions: Set<SessionID>? = nil,
    ) -> SessionStatus.Signals {
        let currentWork = work.map { WorkerActivity.isCurrent($0, now: CockpitFactsClock.now) } ?? false
        // Callers walking every session pass `claudeDecisionSessionIDs()`, read once.
        let decision = decisions.map { session.isClaudeSession && $0.contains(session.id) }
            ?? claudeAwaitsDecision(session)
        let observedActivity = sidebarActivity(
            for: session, goalStatus: goalStatus, threadStatus: threadStatus,
            hasActiveTurn: hasActiveTurn, hasBackgroundWork: currentWork && (work?.runningBackground ?? 0) > 0,
            claudeDecision: decision,
        )
        let activity = observedActivity == .background && !currentWork ? .idle : observedActivity
        let codexContext = session.providerDescriptor.supportsCodexGoalProtocol
        return .init(
            activity: activity,
            activeSubagents: currentWork ? work?.runningSubagents ?? 0 : 0,
            backgroundTasks: currentWork ? work?.runningBackground ?? 0 : 0,
            goalComplete: goalStatus == "complete" || completedTask || CockpitGoallessFinish.isFinished(session.id),
            // Not answers on their way (`waitingSessionIDs`), nor what is all put off (`snoozedOnlySessionIDs`).
            hasOpenQuestion: SessionStatus.Signals.asks(
                question: questionCenter.attentionSessionIDs.contains(session.id),
                decision: decision, activity: activity,
            ),
            hasFailure: SessionStatus.Signals.isFailure(
                restorationFailed: session.hasRestorationFailure,
                activityFailed: session.activity == .failed || AntigravitySilentStarts.failed.contains(session.id)
                    || CodexScreenActivity.shared.failedEndpoints.contains(session.id),
                tileVisible: workspaceTiles.isVisible(session.id),
                workingDirectoryRemoved: workingDirectoryRemoved(session),
            ),
            isLimited: usageLimited(session, goalStatus: goalStatus),
            isOutOfCredit: sessionCreditRefused(session),
            isGoalPaused: codexContext && goalStatus == "paused",
            isScopeStopped: CockpitGlobalStopPolicy.shared.isStopped || scopeStopped(session),
            stopOrigin: CockpitScopeStopLatch.shared.stopOrigin(session: session.id, project: session.projectID),
            // `.pending` is durable intent, not proof that a restore is currently executing. A
            // restart can leave it behind until the user explicitly opens the preserved tile.
            isRestoring: CockpitRestoreInFlight.showsProgress(for: session.id),
            // Until its transcript was read to the end nobody knows whether a Claude session rests.
            // OpenCode and Antigravity have no Codex thread or Goal channel: their live screen is
            // the evidence, so an unread native context must not keep them "checking" or "unavailable".
            workUnknown: session.isClaudeSession ? !currentWork : codexContext && (activity == .idle
                && (hasActiveTurn == nil && (threadStatus.map {
                    ["unknown", "notLoaded", "systemError"].contains($0)
                } ?? true) || SessionStatus.Signals.omitsWork(work, isCurrent: currentWork))),
            // A process alone, or an unbound `notLoaded`/`unknown` read, never proves the
            // original native state. Terminal work and questions already outrank this fallback.
            contextUnavailable: codexContext && activity == .idle
                && runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true && !hasNativeStatusEvidence,
            processDetached: processDetached(session),
        )
    }

    /// Not attached by this app run while the PTY host still lists the tile's process (TC#66).
    private func processDetached(_ session: WorkspaceSession) -> Bool {
        SessionStatus.Signals.processDetached(
            lifecycle: runtimeStore.runtime(for: session.id)?.lifecycle.state, session: session.id,
            hostKeys: CockpitWriterClaimObservation.servedKeys,
        )
    }

    private func usageLimited(_ session: WorkspaceSession, goalStatus: String?) -> Bool {
        if session.isClaudeSession {
            return ClaudeActivityMonitor.shared.limited.contains(session.id)
        }
        if Self.isLimitedGoal(goalStatus) {
            return true
        }
        // An OpenCode turn reports its provider limit in the session export, not on the TUI screen;
        // the read happens where the turn runs (`readOpenCodeTurnLimits`) and this is the one status.
        switch session.provider {
        case .openCode:
            return CockpitOpenCodeTurnLimit.isLimited(session)
        case .antigravity:
            return false
        default:
            return CodexScreenActivity.shared.presentationUsageLimited(
                for: session, lifecycle: runtimeStore.runtime(for: session.id)?.lifecycle,
            )
        }
    }

    /// Statuses of all sessions of a project, most urgent first.
    func sessionStatuses(inProject projectID: ProjectID) -> [SessionStatus] {
        let facts = sessionPresentationFacts()
        return workspaceSessions.filter { $0.projectID == projectID }.map { facts.statuses[$0.id] ?? .checking }
            .sorted { $0.urgency < $1.urgency }
    }
}
