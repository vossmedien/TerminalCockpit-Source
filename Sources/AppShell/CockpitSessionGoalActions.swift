import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature
import SwiftUI
import VoiceInputFeature

extension CockpitRootView {
    func sessionGoalControl(for session: WorkspaceSession) -> SessionGoalControl {
        _ = sessionGoalUIRevision
        let snapshot = cachedSessionGoal(session)
        let isRunning = runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
        let action = isRunning ? snapshot?.state.action ?? .inspect : .inspect
        let supportsThreadlessGoal = session.isAntigravitySession && isRunning
        return .init(action: action, enabled: (session.threadID != nil || supportsThreadlessGoal) && isPrimaryWindow) {
            guard requirePrimaryWindow() else { return }
            pendingSessionGoal = .init(session: session, action: action, expected: snapshot)
        }
    }

    func sessionGoalSheet(_ request: SessionGoalRequest) -> some View {
        let runtime = runtimeStore.runtime(for: request.session.id)
        let process = runtime?.lifecycle.processIdentifier
        let current: @MainActor @Sendable () -> Bool = {
            guard isPrimaryWindow,
                  let active = windowRegistry.hotSession(for: request.session.id),
                  SessionGoalBinding(request.session).matches(active),
                  active.permissions == request.session.permissions,
                  active.provider == request.session.provider,
                  runtimeStore.runtime(for: request.session.id) === runtime,
                  runtime?.lifecycle.processIdentifier == process
            else { return false }
            return true
        }
        return SessionGoalSheet(
            request: request, voice: voiceInputController,
            load: {
                guard current() else { throw SessionInputNotWanted() }
                let result = try await readSessionGoal(request.session)
                guard current() else { throw SessionInputNotWanted() }
                return result
            },
            apply: { action, draft, expected in
                guard current(), runtime?.lifecycle.isRunning == true else { throw SessionInputNotWanted() }
                return try await applySessionGoal(
                    action,
                    draft: draft,
                    expected: expected,
                    session: request.session,
                    stillWanted: { current() && runtime?.lifecycle.isRunning == true },
                )
            },
            dictate: { startGoalDictation(request.session) },
            canApply: runtime?.lifecycle.isRunning == true,
        )
    }

    func cachedSessionGoal(_ session: WorkspaceSession) -> SessionGoalSnapshot? {
        _ = CockpitClaudeGoalWaitChanges.shared.revision
        if session.isClaudeSession {
            if let wait = CockpitClaudeGoalWaits.wait(for: session.id), wait.matches(session) {
                return .init(
                    state: wait.isManual && wait.pauseConfirmed != true ? .pausePending : .paused,
                    objective: wait.goal,
                )
            }
            return ClaudeActivityMonitor.shared.goalObservation(for: session)
        }
        if session.isAntigravitySession {
            if let goal = CockpitSessionAgentModes.shared.activeGoal(for: session.id) {
                return .init(state: .active, objective: goal)
            }
            return .init(state: .absent, objective: nil)
        }
        guard let observation = nativeGoalObservation(for: session) else { return nil }
        return Self.goalSnapshot(observation.goal)
    }

    func nativeGoalObservation(for session: WorkspaceSession) -> CockpitNativeGoalObservation.Observation? {
        CockpitNativeGoalObservation.latestGoals.first(where: {
            $0.reference.sessionID == session.id && $0.reference.accountID == session.accountID
                && $0.reference.historyAccountID == session.effectiveHistoryAccountID
                && $0.reference.threadID == session.threadID
                && CockpitFactsClock.within(90, of: $0.observedAt, now: CockpitFactsClock.now, closed: false)
        })
    }

    /// A newer confirmed absence also supersedes an older cached Goal. A later independent
    /// read can still update a coordinator snapshot that has not refreshed yet.
    func freshGoalStatus(for session: WorkspaceSession, snapshot: OrchestrationRuntimeSnapshot?) -> String? {
        let observation = nativeGoalObservation(for: session)
        return CockpitNativeGoalObservation.freshestStatus(
            coordinator: snapshot.map { ($0.goalStatus, $0.goalReadStartedAt) },
            independent: observation.map { ($0.goal?.state.rawValue, $0.readStartedAt) },
        )
    }

    /// The goal state of the session's own conversation, from the freshest native reading.
    func currentGoalStatus(of session: WorkspaceSession) -> String? {
        let candidate = orchestration?.nativeDisplaySnapshots(observedAfter: Date().addingTimeInterval(-90))[session.id]
        let native = candidate.flatMap { OrchestrationCurrentSession.matches($0.identity, session) ? $0 : nil }
        return freshGoalStatus(for: session, snapshot: native)
    }

    static func goalSnapshot(_ goal: CodexThreadGoalSnapshot?) -> SessionGoalSnapshot {
        guard let goal else { return .init(state: .absent, objective: nil) }
        return .init(state: .init(rawValue: goal.state.rawValue) ?? .unknown, objective: goal.objective, native: goal)
    }
}
