import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

/// What a session is doing, as the sidebar shows it: a running process alone is not "working".
enum SidebarSessionActivity: Equatable {
    case working
    /// The turn ended, but background shells, monitors or subagents the session started still run.
    case background
    case waiting
    /// A native goal stalled; only an actual input request says the user needs to act.
    case blocked
    case idle
    case stopped
    case sleeping
    case resourceWaiting
    case resourceUnknown

    /// In a turn or with background work running; neither idle nor waiting for the user.
    var isBusy: Bool {
        self == .working || self == .background
    }

    static func nativeTurnEvidence(status: String, activeTurnID: String?, turnListRead: Bool = false) -> Bool? {
        if turnListRead {
            return activeTurnID != nil
        }
        if activeTurnID != nil {
            return true
        }
        return status == "idle" ? false : nil
    }

    /// Supervised sessions use the coordinator's fresh goal and thread status; other sessions
    /// the session catalog's thread status. A blocked goal can wait on an external prerequisite;
    /// an exhausted token budget needs the user to raise it or set a new goal. A
    /// goal held by the usage limit waits for its reset (`isLimitedGoal`), no question to the user.
    static func resolve(
        isRunning: Bool, goalStatus: String?, threadStatus: String?, catalogStatus: CodexSessionStatus?,
        hasActiveTurn: Bool? = nil, hasBackgroundWork: Bool = false,
    ) -> Self {
        guard isRunning else { return .stopped }
        if goalStatus == "budgetLimited" {
            return .waiting
        }
        if let threadStatus {
            return nativeThreadActivity(
                threadStatus, goalStatus: goalStatus, hasActiveTurn: hasActiveTurn,
                hasBackgroundWork: hasBackgroundWork,
            )
        }
        if hasBackgroundWork {
            return .background
        }
        if goalStatus == "blocked" {
            return .blocked
        }
        switch catalogStatus {
        case .active: return .working
        case .waitingOnApproval, .waitingOnUserInput: return .waiting
        default: return .idle
        }
    }

    private static func nativeThreadActivity(
        _ status: String, goalStatus: String?, hasActiveTurn: Bool?, hasBackgroundWork: Bool,
    ) -> Self {
        if status.localizedCaseInsensitiveContains("waiting") {
            return .waiting
        }
        if let hasActiveTurn {
            if hasActiveTurn {
                return .working
            }
            if hasBackgroundWork {
                return .background
            }
            return goalStatus == "blocked" ? .blocked : .idle
        }
        if status == "active" {
            return .working
        }
        return goalStatus == "blocked" ? .blocked : .idle
    }

    /// A Claude session: in a turn, else with anything of its background work running, subagents
    /// included, else waiting for a decision, else idle. What runs stays visible here, e.g. for
    /// what a restart ends; the shared status still puts the decision first (`sessionSignals`).
    static func claude(isRunning: Bool, isWorking: Bool, work: SessionBackgroundWork?, waits: Bool) -> Self {
        guard isRunning else { return .stopped }
        if isWorking {
            return .working
        }
        if work?.running.isEmpty == false {
            return .background
        }
        return waits ? .waiting : .idle
    }
}

extension CockpitRootView {
    /// The coordinator knows when a Claude session waits for the user's decision, until the user
    /// writes to the session: an answer typed in the tile, in a dialog or sent from a card counts at
    /// once, not only after the next assessment, in a task the coordinator judges again
    /// (`OrchestrationController.currentStatus(of:userTurnAt:)`).
    func claudeAwaitsDecision(_ session: WorkspaceSession) -> Bool {
        guard session.isClaudeSession, let orchestration else { return false }
        let turn = SessionUserTurns.decisionTurn(session.id)
        return orchestration.state.tasks.contains {
            $0.responsibleSession?.sessionID == session.id && !$0.isArchived
                && orchestration.currentStatus(of: $0, userTurnAt: turn) == .decisionRequired
        }
    }

    /// The sessions `claudeAwaitsDecision` holds for (callers check that it is a Claude session),
    /// from one walk of the tasks: asked per tile, every tile copied every task (sample of build
    /// 1603: ~7 % of the main thread in the root body and the loop's status reads).
    func claudeDecisionSessionIDs() -> Set<SessionID> {
        guard let orchestration else { return [] }
        var result = Set<SessionID>()
        for task in orchestration.state.tasks where !task.isArchived {
            guard let id = task.responsibleSession?.sessionID, !result.contains(id),
                  orchestration.currentStatus(of: task, userTurnAt: SessionUserTurns.decisionTurn(id))
                  == .decisionRequired
            else { continue }
            result.insert(id)
        }
        return result
    }

    /// A Codex goal held by its account's usage limit, which resets by itself.
    nonisolated static func isLimitedGoal(_ goalStatus: String?) -> Bool {
        goalStatus == "usageLimited"
    }

    /// Callers walking many sessions pass the `nativeDisplaySnapshots` they read once; each read
    /// walks every task (n² per loop tick with 50 tiles, up to 7 % of the main thread).
    func sidebarActivity(
        for session: WorkspaceSession, snapshots: [SessionID: OrchestrationRuntimeSnapshot]? = nil,
        decisions: Set<SessionID>? = nil,
    ) -> SidebarSessionActivity {
        let candidate = (snapshots ?? orchestration?.nativeDisplaySnapshots(
            observedAfter: Date().addingTimeInterval(-90),
        ))?[session.id]
        let native = candidate.flatMap { OrchestrationCurrentSession.matches($0.identity, session) ? $0 : nil }
        let runtime = runtimeStore.runtime(for: session.id)
        let activity = CockpitNativeQuestions.presentationActivity(
            for: session, runtime: runtime, coordinator: native,
        )
        return sidebarActivity(
            for: session, goalStatus: freshGoalStatus(for: session, snapshot: native),
            threadStatus: activity.status, hasActiveTurn: activity.hasActiveTurn,
            hasBackgroundWork: native?.backgroundWork.map { work in
                WorkerActivity.isCurrent(work, now: Date()) && work.runningBackground > 0
            } == true,
            claudeDecision: decisions.map { $0.contains(session.id) },
        )
    }

    func sidebarActivity(
        for session: WorkspaceSession, goalStatus: String?, threadStatus: String?, hasActiveTurn: Bool? = nil,
        hasBackgroundWork: Bool = false, claudeDecision: Bool? = nil,
    ) -> SidebarSessionActivity {
        if let resource = CockpitResourceComposition.shared.state(for: session.id) {
            switch resource.kind {
            case .sleeping: return .sleeping
            case .waiting, .transitioning: return .resourceWaiting
            case .unknown: return .resourceUnknown
            }
        }
        if session.isClaudeSession {
            return claudeSidebarActivity(session, decision: claudeDecision)
        }
        if CodexScreenActivity.shared.failedEndpoints.contains(session.id) {
            return .idle
        }
        // A fresh turn-list read also settles an unloaded thread: an old terminal hint cannot
        // keep a completed turn marked as working after the native read found no active turn.
        if let threadStatus, threadStatus != "systemError",
           hasActiveTurn != nil || !["unknown", "notLoaded"].contains(threadStatus) {
            return SidebarSessionActivity.resolve(
                isRunning: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
                goalStatus: goalStatus, threadStatus: threadStatus, catalogStatus: nil,
                hasActiveTurn: hasActiveTurn, hasBackgroundWork: hasBackgroundWork,
            )
        }
        if CodexScreenActivity.shared.waiting[session.id] != nil,
           runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
            return .waiting
        }
        if CodexScreenActivity.shared.working.contains(session.id),
           runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
            return .working
        }
        return SidebarSessionActivity.resolve(
            isRunning: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
            goalStatus: goalStatus, threadStatus: threadStatus,
            // The navigation catalog may be older than the current turn; it is not an idle/work receipt.
            catalogStatus: nil, hasActiveTurn: hasActiveTurn, hasBackgroundWork: hasBackgroundWork,
        )
    }

    private func claudeSidebarActivity(_ session: WorkspaceSession, decision: Bool?) -> SidebarSessionActivity {
        let isRunning = runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
        let isWorking = ClaudeActivityMonitor.shared.working.contains(session.id)
        if isRunning, !isWorking {
            if ClaudeActivityMonitor.shared.blocked.contains(session.id) {
                return .waiting
            }
            if let screen = claudeScreenFallback(session) {
                return screen
            }
        }
        return .claude(
            isRunning: isRunning, isWorking: isWorking,
            work: ClaudeActivityMonitor.shared.work[session.id],
            waits: decision ?? claudeAwaitsDecision(session),
        )
    }
}

extension CockpitRootView {
    /// Only while Claude has neither reported through a hook nor written a transcript (a fresh
    /// process): the screen patterns stand in, never against a report of Claude itself.
    func claudeScreenFallback(_ session: WorkspaceSession) -> SidebarSessionActivity? {
        let resolution = ClaudeActivityMonitor.shared.resolutions[session.id]
        guard resolution == nil || (resolution?.source == .transcript && resolution?.reportedAt == nil),
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle else { return nil }
        return SidebarSessionActivity.claudeScreen(
            CodexScreenActivity.shared.presentationClaudeState(for: session.id, lifecycle: lifecycle),
        )
    }
}

extension SidebarSessionActivity {
    /// Claude's screen without a hook may show work, never a wait: a dialog waits for the user only once
    /// a hook reports it (`ClaudeActivityMonitor.blocked`, TC#142, ADR 0067).
    static func claudeScreen(_ state: ScreenAgentState) -> Self? {
        switch state {
        case .working: .working
        case .blocked, .idle, .unknown: nil
        }
    }
}

extension SidebarSessionActivity {
    var resourceStatus: SessionStatus? {
        switch self {
        case .sleeping: .sleeping
        case .resourceWaiting: .resourceWaiting
        case .resourceUnknown: .resourceUnknown
        default: nil
        }
    }
}
