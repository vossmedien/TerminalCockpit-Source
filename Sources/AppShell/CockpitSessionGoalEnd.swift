import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import SchedulingFeature

/// Ends a tile's native goal on request of its lead, the coordinator or the operator.
enum CockpitSessionGoalEnd {
    static func interruptsTurn(caller: SessionID?, target: SessionID) -> Bool {
        caller != target
    }

    static let ownEndGrace: TimeInterval = 120
    static func isEnded(_ state: SessionGoalSnapshot.State) -> Bool {
        state == .absent || state == .complete
    }

    static func interruptsTurnFirst(working: Bool, dialogOpen: Bool, userTyping: Bool, typingBusy: Bool) -> Bool {
        working && !dialogOpen && !userTyping && !typingBusy
    }
}

extension CockpitRootView {
    /// One line for the receipt; throws when the end was not confirmed.
    func endSessionGoal(
        _ session: WorkspaceSession, reason: String, expectedObjective: String? = nil, interruptsTurn: Bool = false,
        waitsForTurnEnd: Bool = false,
    ) async throws -> String {
        let claimed = session.isClaudeSession && CockpitDeferredGoalClears.ending.insert(session.id).inserted
        guard claimed || !session.isClaudeSession else { throw CockpitSessionGoalEnd.AlreadyEnding() }
        defer {
            if claimed {
                CockpitDeferredGoalClears.ending.remove(session.id)
            }
        }
        let label = await warnBeforeEndingScheduledGoal(session)
        let outcome = try await endGoalForProvider(
            session, label: label, expectedObjective: expectedObjective,
            interruptsTurn: interruptsTurn, waitsForTurnEnd: waitsForTurnEnd,
        )
        if let stoppedResult = outcome.stopped {
            return stoppedResult
        }
        guard await confirmSessionGoalEnded(session) else {
            throw NativeControlError(String(localized: "\(label): Zielende nicht bestätigt.", bundle: .main))
        }
        sessionGoalUIRevision += 1
        CockpitOrchestrationLog.logger.notice("session goal ended in \(session.project, privacy: .public)")
        let suffix = outcome.fallbackReason.map { " (\(ClaudeGoalChannel.fallbackNote($0)))" } ?? ""
        return String(localized: "\(label): Ziel beendet (\(reason)). Verlauf bleibt erhalten.", bundle: .main) + suffix
    }

    private func endGoalForProvider(
        _ session: WorkspaceSession, label: String, expectedObjective: String?,
        interruptsTurn: Bool, waitsForTurnEnd: Bool,
    ) async throws -> (stopped: String?, fallbackReason: String?) {
        var fallbackReason: String?
        if session.isClaudeSession {
            if expectedObjective != nil {
                try await Self.requireObjective(expectedObjective, current: readClaudeSessionGoal(session).objective)
            }
            CockpitClaudeGoalWaits.set(nil, for: session.id)
            CockpitClaudeGoals.set(nil, for: session.id)
            guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else {
                return (
                    String(localized: "\(label): gespeichertes Ziel entfernt (Session läuft nicht).", bundle: .main),
                    nil,
                )
            }
            try await clearClaudeGoalOrHold(
                session, interruptsTurn: interruptsTurn, waitsForTurnEnd: waitsForTurnEnd,
            ) { [self] in
                fallbackReason = try await clearClaudeGoal(
                    session, interruptsTurn: interruptsTurn, waitsForTurnEnd: waitsForTurnEnd,
                )
            }
        } else if session.isAntigravitySession {
            try await endAntigravityGoal(
                session,
                expectedObjective: expectedObjective,
                waitsForTurnEnd: waitsForTurnEnd,
            )
        } else {
            try await completeCodexSessionGoal(session, expectedObjective: expectedObjective)
        }
        return (nil, fallbackReason)
    }

    private func clearClaudeGoal(
        _ session: WorkspaceSession, interruptsTurn: Bool, waitsForTurnEnd: Bool,
    ) async throws -> String? {
        guard !claudeDialogIsOpen(session.id) else { throw ClaudeDialogOpenError() }
        let transcript = try? await readClaudeGoalTranscript(session)
        let reason: String
        switch await relaunchClaudeWithGoalCommand(
            "/goal clear", in: session, allowsInterrupt: interruptsTurn, transcript: transcript,
        ) {
        case .relaunched: return nil
        case .blocked: throw SessionInputNotWanted()
        case let .fallback(text): reason = text
        }
        ClaudeGoalChannel.logFallback(action: "goal_clear", session: session, reason: reason)
        let binding = SessionGoalBinding(session), lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
        let pid = lifecycle?.processIdentifier, generation = lifecycle?.userInputGeneration
        if interruptsTurn {
            await interruptGoalTurn(session.id)
        }
        let clear: @MainActor (TimeInterval) async throws -> Void = { deadline in
            try await typeWhenFree(
                "/goal clear", into: session.id, deadline: deadline, waitsOnDialog: false, stillWanted: {
                    let current = runtimeStore.runtime(for: session.id)?.lifecycle
                    return current === lifecycle && current?.processIdentifier == pid
                        && current?.userInputGeneration == generation
                        && workspaceSessions.contains { $0.id == session.id && binding.matches($0) }
                },
            )
        }
        guard waitsForTurnEnd else {
            try await clear(CockpitSessionInputs.goalDeadline)
            return reason
        }
        do {
            try await clear(CockpitSessionGoalEnd.ownEndGrace)
        } catch where CockpitSessionInputs.isWaitable(error, waitsOnDialog: false) {
            await interruptGoalTurn(session.id)
            try await clear(CockpitSessionInputs.goalDeadline)
        }
        return reason
    }

    /// Marked Escape fallback (measured on Claude 2.1.337: SIGINT exits with 0).
    private func interruptGoalTurn(_ sessionID: SessionID) async {
        guard let lifecycle = runtimeStore.runtime(for: sessionID)?.lifecycle,
              CockpitSessionGoalEnd.interruptsTurnFirst(
                  working: ClaudeActivityMonitor.shared.working.contains(sessionID),
                  dialogOpen: ClaudeDialogGuard.isOpen(sessionID, screen: lifecycle.liveScreenText),
                  userTyping: claudeUserIsTyping(sessionID), typingBusy: claudeTypingIsBusy(sessionID),
              ) else { return }
        let id = sessionID.rawValue
        CockpitOrchestrationLog.logger.notice(
            "goal turn interrupt (\(id, privacy: .public)): getippt (Fallback): Esc (SIGINT beendet Claude)",
        )
        try? lifecycle.send(Data("\u{1b}".utf8))
        try? await Task.sleep(for: .milliseconds(1500))
    }

    private func warnBeforeEndingScheduledGoal(_ session: WorkspaceSession) async -> String {
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        if let scheduling = automation?.scheduling {
            guard await (try? scheduling.refresh()) != nil else { return label }
            let target = ScheduledSessionTarget(
                sessionID: session.id, projectID: session.projectID, accountID: session.accountID,
                provider: automationProvider(for: session.accountID), threadID: session.threadID,
            )
            if let warning = ScheduledSessionWait.goalEndWarning(actions: scheduling.actions, target: target) {
                await orchestration?.noteInChat("\(label): \(warning)")
                CockpitSessionNotices.post(
                    .init(kind: .stalled, title: "Zeitplanbindung endet", body: warning),
                    sessionID: session.id,
                )
            }
        }
        return label
    }

    /// `ziel_beenden`: the direct user chat may end any goal; a session's own request only its own or
    /// its workers' goals.
    func endGoalForCoordinator(
        _ action: OrchestratorAction, origin: SessionID?, userDirected: Bool,
    ) async throws -> String {
        let session = try requireSession(action.session, origin: origin)
        guard userDirected || CockpitSessionGoalEnd.permits(
            target: session.id, caller: origin, links: CockpitWorkerLinks.shared.links,
            projectLead: projectLeadOfWorker(session),
        ) else {
            throw NativeControlError(String(
                localized: "Nur die Session selbst, ihr Lead oder der Nutzer beendet dieses Ziel.",
                bundle: .main,
            ))
        }
        let reason = action.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return try await endSessionGoal(
            session, reason: reason.isEmpty ? String(localized: "ohne Begründung", bundle: .main) : reason,
            interruptsTurn: CockpitSessionGoalEnd.interruptsTurn(caller: origin, target: session.id),
            waitsForTurnEnd: origin == session.id,
        )
    }

    /// A queued `cockpit_session_goal` / `session-goal --clear` request; rights as for stopping.
    func runningGoalTile(_ reference: String) -> (session: WorkspaceSession?, line: String?) {
        do {
            let target = try TileReference.resolve(reference, among: workspaceSessions)
            guard let session = bulkRuntimeSessions.first(where: { $0.id == target }) else {
                return (nil, String(localized: "Keine offene oder laufende Kachel \(reference).", bundle: .main))
            }
            return (session, nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    func persistGoalRuntimeResult(
        _ request: CockpitInboxFeature.SessionGoalRequest, applied: Int, line: String, inbox: DelegationInbox,
        reason: String? = nil,
    ) async {
        await persistRuntimeControlResult(
            .init(
                requestID: request.id, applied: applied, total: 1, lines: [line],
                phase: reason == nil ? nil : .blocked, reason: reason,
            ),
            inbox: inbox,
        )
    }

    func takesSessionGoalSet(_ request: CockpitInboxFeature.SessionGoalRequest, inbox: DelegationInbox) async -> Bool {
        do {
            let admitted = try CockpitControlGate.admit(request)
            guard request.clear != true else {
                startSessionGoalEnd(request, admitted: admitted, inbox: inbox)
                return false
            }
            if admitted.tile != nil, try CockpitControlGate.caller(admitted, named: request.caller)
                != (try? TileReference.resolve(request.session, among: workspaceSessions)) {
                throw SessionControlRefusal.foreignTarget
            }
            return true
        } catch {
            await persistGoalRuntimeResult(request, applied: 0, line: error.localizedDescription, inbox: inbox)
            return false
        }
    }

    func runSessionGoalEnd(
        _ request: CockpitInboxFeature.SessionGoalRequest, admitted: CockpitControlGate.Admitted,
        inbox: DelegationInbox,
    ) async {
        // The same resolution as setting a goal, so both paths take one tile ID form.
        let resolved = runningGoalTile(request.session)
        guard let session = resolved.session else {
            await persistGoalRuntimeResult(request, applied: 0, line: resolved.line ?? "", inbox: inbox)
            return
        }
        let (applied, line, reason) = await endSessionGoal(for: request, admitted: admitted, session: session)
        await persistGoalRuntimeResult(request, applied: applied, line: line, inbox: inbox, reason: reason)
    }

    private func endSessionGoal(
        for request: CockpitInboxFeature.SessionGoalRequest, admitted: CockpitControlGate.Admitted,
        session: WorkspaceSession,
    ) async -> (applied: Int, line: String, reason: String?) {
        let caller = Result { try CockpitControlGate.caller(admitted, named: request.caller) }
        let links = CockpitWorkerLinks.shared.links, projectLead = projectLeadOfWorker(session)
        guard case let .success(caller) = caller, CockpitSessionGoalEnd.permits(
            target: session.id, caller: caller, links: links, projectLead: projectLead,
        ) else {
            let text = "Nur die Session selbst, ihr Lead oder der Projekt-Lead beendet dieses Ziel; nichts geändert."
            return (0, String(localized: String.LocalizationValue(text), bundle: .main), nil)
        }
        if CockpitSessionGoalEnd.admitsOnlyAsProjectLead(
            target: session.id, caller: caller, links: links, projectLead: projectLead,
        ) {
            let lead = caller?.rawValue.uuidString ?? "", worker = session.id.rawValue.uuidString
            CockpitOrchestrationLog.logger.notice(
                "project lead \(lead, privacy: .public) ends the goal of worker \(worker, privacy: .public)",
            )
        }
        do {
            let interrupts = CockpitSessionGoalEnd.interruptsTurn(caller: caller, target: session.id)
            return try await (1, endSessionGoal(
                session, reason: request.goal, interruptsTurn: interrupts, waitsForTurnEnd: !interrupts,
            ), nil)
        } catch where CockpitSessionGoalEnd.isPending(error) {
            return (0, error.localizedDescription, nil)
        } catch {
            let label = SessionDisplayName.label(for: session, among: workspaceSessions)
            let line = CockpitSessionGoalEnd.failureLine(label: label, error: error)
            return (0, line, CockpitSessionGoalEnd.unconfirmedReason)
        }
    }
}
