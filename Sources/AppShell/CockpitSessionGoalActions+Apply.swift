import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import VoiceInputFeature

extension CockpitRootView {
    func readSessionGoal(_ session: WorkspaceSession) async throws -> SessionGoalSnapshot {
        if session.isClaudeSession {
            return try await readClaudeSessionGoal(session)
        }
        if session.isAntigravitySession {
            guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else {
                throw NativeControlError(String(localized: "Zielzustand nicht bestätigt", bundle: .main))
            }
            if let goal = CockpitSessionAgentModes.shared.activeGoal(for: session.id) {
                return .init(state: .active, objective: goal)
            }
            return .init(state: .absent, objective: nil)
        }
        guard let commands = sessionCommands, let thread = session.threadID else {
            throw NativeControlError(String(localized: "Zielzustand nicht bestätigt", bundle: .main))
        }
        return try await Self.goalSnapshot(commands.readThreadGoal(accountID: session.accountID, threadID: thread))
    }

    func applySessionGoal(
        _ action: SessionGoalAction, draft: String, expected: SessionGoalSnapshot, session: WorkspaceSession,
        stillWanted: @escaping @MainActor @Sendable () -> Bool,
    ) async throws -> SessionGoalSnapshot {
        let authorized = try sessionGoalAuthorization(action, session: session, stillWanted: stillWanted)
        guard authorized() else { throw SessionInputNotWanted() }
        let current = try await readSessionGoal(session)
        guard authorized(), current.sameGoal(as: expected), current.state == expected.state else {
            throw NativeControlError(String(
                localized: "Das Ziel hat sich geändert; bitte erneut prüfen.",
                bundle: .main,
            ))
        }
        if session.isClaudeSession {
            try await applyClaudeSessionGoal(
                action, draft: draft, snapshot: current, session: session, stillWanted: authorized,
            )
        } else if session.isAntigravitySession {
            try await applyAntigravitySessionGoal(
                action, draft: draft, snapshot: current, session: session, stillWanted: authorized,
            )
        } else {
            try await applyCodexSessionGoal(
                action, draft: draft, snapshot: current, session: session, stillWanted: authorized,
            )
        }
        guard authorized() else { throw SessionInputNotWanted() }
        let result = try await readSessionGoal(session)
        sessionGoalUIRevision += 1
        return result
    }

    private func applyAntigravitySessionGoal(
        _ action: SessionGoalAction, draft: String, snapshot: SessionGoalSnapshot, session: WorkspaceSession,
        stillWanted: @escaping @MainActor @Sendable () -> Bool,
    ) async throws {
        switch action {
        case .formulate:
            try await createDraftSessionGoal(draft, snapshot: snapshot, session: session, stillWanted: stillWanted)
        case .pause:
            _ = try await endSessionGoal(session, reason: "Manuell pausiert")
        case .resume:
            guard let objective = snapshot.objective, !objective.isEmpty else {
                throw SessionInputNotWanted()
            }
            try await setSessionGoal(objective, in: session, allowsDriverFallback: false, stillWanted: stillWanted)
        case .inspect:
            return
        }
    }

    private func sessionGoalAuthorization(
        _ action: SessionGoalAction, session: WorkspaceSession,
        stillWanted: @escaping @MainActor @Sendable () -> Bool,
    ) throws -> @MainActor @Sendable () -> Bool {
        let permit: CockpitGlobalStopPermit? = action == .pause ? nil
            : try CockpitScopeStopLatch.shared.requireWorkAllowed(session: session.id, project: session.projectID)
        if action != .pause {
            try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
        }
        return {
            guard stillWanted() else { return false }
            guard let permit else { return true }
            do {
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                try CockpitScopeStopLatch.shared.requireAllowed(session: session.id, project: session.projectID)
                try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
                return true
            } catch { return false }
        }
    }

    func startGoalDictation(_ session: WorkspaceSession) {
        guard requirePrimaryWindow(), voiceInputController.phase == .idle
            || (voiceInputController.target == .goalDraft(session.id) && voiceInputController.phase == .failed)
        else { return }
        Task {
            guard pendingSessionGoal?.session.id == session.id else { return }
            await voiceInputController.start(
                target: .goalDraft(session.id),
                localeIdentifier: preferredVoiceLocaleIdentifier.isEmpty ? nil : preferredVoiceLocaleIdentifier,
                recognitionContext: .init(
                    projectName: session.project, workingDirectoryPath: session.path,
                    customTerms: VoiceInputCustomVocabulary.terms(from: voiceCustomTerms),
                    prefersPreciseLocalTranscription: LiveDictationPolicy.transcribesAgain(
                        precise: usesPreciseLocalTranscription, liveTextVisible: true,
                    ),
                ),
            )
        }
    }

    func createDraftSessionGoal(
        _ draft: String, snapshot: SessionGoalSnapshot, session: WorkspaceSession,
        stillWanted: @escaping @MainActor @Sendable () -> Bool,
    ) async throws {
        let goal = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard snapshot.state == .absent, !goal.isEmpty,
              !session.isClaudeSession || goal.count <= CockpitClaudeGoals.maximumConditionLength else {
            throw SessionInputNotWanted()
        }
        try await setSessionGoal(goal, in: session, allowsDriverFallback: false, stillWanted: stillWanted)
        guard await confirmGoal(goal, in: session, stillWanted: stillWanted, strict: true) else {
            throw NativeControlError(String(localized: "Zielzustand nicht bestätigt", bundle: .main))
        }
    }

    func confirmSessionGoalEnded(_ session: WorkspaceSession) async -> Bool {
        if session.isAntigravitySession {
            return CockpitSessionAgentModes.shared.activeGoal(for: session.id) == nil
        }
        let until = Date().addingTimeInterval(CockpitSessionInputs.confirmation)
        while Date() < until, !Task.isCancelled {
            if let state = try? await readSessionGoal(session).state, CockpitSessionGoalEnd.isEnded(state) {
                return true
            }
            try? await Task.sleep(for: .seconds(2))
        }
        return false
    }

    func stoppedGoalResult(
        _ request: CockpitInboxFeature.SessionGoalRequest, session: WorkspaceSession,
        label: String, scopeStopped: Bool, inbox _: DelegationInbox,
    ) async -> (applied: Int, line: String)? {
        let isRunning = runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
        if session.isClaudeSession, scopeStopped || !isRunning {
            CockpitClaudeGoals.set(request.goal, for: session.id)
            return (
                1,
                String(localized: "\(label): Ziel gespeichert, wird beim nächsten Start gesetzt.", bundle: .main),
            )
        }
        if session.isAntigravitySession, !isRunning {
            return (
                0,
                String(localized: "\(label): Google-AI-Session läuft nicht; für /goal zuerst starten.", bundle: .main),
            )
        }
        return nil
    }
}
