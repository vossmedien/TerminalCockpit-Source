import ClaudeCLIAdapter
import CoreDomain
import Foundation
import OrchestrationFeature

@MainActor
enum CockpitSessionInputs {
    /// How long inputs wait for a free composer, a user answer, a goal, or confirmation.
    static let deadline: TimeInterval = 10 * 60
    static let answerDeadline: TimeInterval = 5 * 60
    static let goalDeadline: TimeInterval = 30
    static let retryInterval: Duration = .seconds(3)
    static let confirmation: TimeInterval = 120
    private static var goalsInFlight: [SessionID: Int] = [:]

    static func isDeliveringGoal(_ sessionID: SessionID) -> Bool {
        goalsInFlight[sessionID, default: 0] > 0
    }

    static func beginGoal(_ sessionID: SessionID) {
        goalsInFlight[sessionID, default: 0] += 1
    }

    static func endGoal(_ sessionID: SessionID) {
        let left = goalsInFlight[sessionID, default: 1] - 1
        goalsInFlight[sessionID] = left > 0 ? left : nil
    }

    /// Only a busy or not yet ready input is worth waiting for; anything else fails at once.
    static func isWaitable(_ error: Error, waitsOnDialog: Bool = true) -> Bool {
        error is ClaudeUserTypingError || error is SessionInputNotReady || error is CockpitTypingBusy
            || (waitsOnDialog && error is ClaudeDialogOpenError)
    }

    /// Letters and digits of a goal's start: Claude and Codex show it wrapped or cut.
    static func sameGoal(_ shown: String, _ sent: String) -> Bool {
        let shown = String(shown.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(80))
        let sent = String(sent.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(80))
        return !sent.isEmpty && (shown.hasPrefix(sent) || sent.hasPrefix(shown)) && shown.count >= min(20, sent.count)
    }

    static func exactGoal(_ shown: String, _ sent: String) -> Bool {
        let normalized = { (value: String) in value.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        return !normalized(sent).isEmpty && normalized(shown) == normalized(sent)
    }
}

extension CockpitRootView {
    /// Types `text` once the session's input is free (waits for typing, draft, lock, dialog or readiness).
    func typeWhenFree(
        _ text: String, into sessionID: SessionID, deadline: TimeInterval = CockpitSessionInputs.deadline,
        waitsOnDialog: Bool = true, instructionID: String? = nil, apiQuestion: ClaudeAPIInputReceipt? = nil,
        apiQuestionStep: QuestionDialog.Step? = nil,
        stillWanted: (() -> Bool)? = nil,
    ) async throws {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let until = Date().addingTimeInterval(deadline)
        let finalCheck: @MainActor () async throws -> Void = {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard stillWanted?() ?? true else { throw SessionInputNotWanted() }
        }
        var conditions = TypingConditions(
            instructionID: instructionID, apiQuestion: apiQuestion, apiQuestionStep: apiQuestionStep,
            lockUntil: until, check: finalCheck, finalCheck: finalCheck,
        )
        // An inbox answer's attempt learns whether a byte may have left: then it is never sent again.
        if let probe = CockpitInboxAnswerQueue.typingProbe {
            conditions.willSendBytes = { probe.mayHaveSent = true }
        }
        var waiting = false
        while true {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard stillWanted?() ?? true else { throw SessionInputNotWanted() }
            do {
                try await typeAnswer(text, into: sessionID, conditions: conditions)
                return
            } catch where CockpitSessionInputs.isWaitable(error, waitsOnDialog: waitsOnDialog) && Date() < until {
                if !waiting {
                    waiting = true
                    let reason = String(describing: type(of: error))
                    CockpitOrchestrationLog.logger.notice(
                        "input for \(sessionID.rawValue, privacy: .public) waits: \(reason, privacy: .public)",
                    )
                }
                try await Task.sleep(for: CockpitSessionInputs.retryInterval)
            }
        }
    }

    /// Codex receives a create-only native goal request over the app-server (P6). Antigravity uses slash `/goal`.
    /// Claude uses `--resume -- '/goal …'` when safe and otherwise falls back to marked typing (or `heldByTile`).
    @discardableResult
    func setSessionGoal(
        _ goal: String, in session: WorkspaceSession, allowsDriverFallback: Bool = true,
        pinsProcess: Bool? = nil, stillWanted: (() -> Bool)? = nil,
    ) async throws -> SessionGoalDelivery {
        guard stillWanted?() ?? true else { throw SessionInputNotWanted() }
        guard !isGoalFreeRole(session.id) else { throw GoalFreeRoleRefusal() }
        if Self.wakesForInput(
            CockpitResourceComposition.shared.sleeps[session.id],
            running: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
        ) {
            _ = await wakeSleepingSessionNow(session.id, explicit: true)
        }
        let session = workspaceSessions.first { $0.id == session.id && $0.threadID == session.threadID } ?? session
        if !session.isClaudeSession, !session.isAntigravitySession {
            CodexTypedFallbacks.lastBySession[session.id] = nil
            try await requestNewCodexGoal(goal, in: session, additionalStillWanted: stillWanted)
            if let entry = CodexTypedFallbacks.lastBySession[session.id],
               entry.context == "new-goal:\(session.id.rawValue.uuidString)" {
                return .typedFallback(reason: entry.reason)
            }
            return .protocolChannel
        }
        if session.isAntigravitySession {
            return try await setAntigravityGoal(goal, in: session, stillWanted: stillWanted)
        }
        return try await setClaudeSessionGoal(
            goal, in: session, allowsDriverFallback: allowsDriverFallback,
            pinsProcess: pinsProcess ?? (stillWanted != nil), stillWanted: stillWanted,
        )
    }

    private func setClaudeSessionGoal(
        _ goal: String, in session: WorkspaceSession, allowsDriverFallback: Bool,
        pinsProcess: Bool, stillWanted: (() -> Bool)?,
    ) async throws -> SessionGoalDelivery {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = CockpitClaudeGoals.goal(for: session.id)
        let conversation = session.threadID.flatMap(UUID.init(uuidString:))
        if let conversation {
            CockpitClaudeGoals.forgetCommand(for: conversation)
        }
        CockpitSessionInputs.beginGoal(session.id)
        defer { CockpitSessionInputs.endGoal(session.id) }
        let command = CockpitClaudeGoals.command(for: trimmed),
            transcript = try? await readClaudeGoalTranscript(session)
        // Clear stored goal during relaunch so #284 does not append `previous` and recovery never applies `trimmed`.
        CockpitClaudeGoals.set(nil, for: session.id)
        let fallbackReason: String
        switch await relaunchClaudeWithGoalCommand(
            command, in: session, allowsInterrupt: false, transcript: transcript,
            pinsProcess: pinsProcess, stillWanted: stillWanted,
            onFailureBeforeRecovery: { CockpitClaudeGoals.set(previous, for: session.id) },
        ) {
        case .relaunched:
            CockpitClaudeGoals.set(trimmed, for: session.id)
            let pid = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier
            conversation.map { CockpitClaudeGoals.adoptStartArgument($0, process: pid, goal: trimmed) }
            return .startArgument
        case .blocked:
            CockpitClaudeGoals.set(previous, for: session.id)
            throw SessionInputNotWanted()
        case let .fallback(reason): fallbackReason = reason
        }
        CockpitClaudeGoals.set(trimmed, for: session.id)
        return try await typeClaudeGoalFallback(
            command, fallbackReason: fallbackReason, previous: previous, conversation: conversation,
            session: session, allowsDriverFallback: allowsDriverFallback, stillWanted: stillWanted,
        )
    }

    private func typeClaudeGoalFallback(
        _ command: String, fallbackReason: String, previous: String?, conversation: UUID?,
        session: WorkspaceSession, allowsDriverFallback: Bool, stillWanted: (() -> Bool)?,
    ) async throws -> SessionGoalDelivery {
        ClaudeGoalChannel.logFallback(action: "goal_set", session: session, reason: fallbackReason)
        do {
            try await typeGoalCommand(command, into: session.id, stillWanted: stillWanted)
        } catch where allowsDriverFallback && CockpitSessionInputs.isWaitable(error) {
            CockpitOrchestrationLog.logger.notice(
                "goal for \(session.project, privacy: .public) left to the driver: \(error, privacy: .public)",
            )
            return .heldByTile(error)
        } catch {
            CockpitClaudeGoals.set(previous, for: session.id)
            throw error
        }
        let pid = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier
        conversation.map { CockpitClaudeGoals.noteTyped($0, process: pid) }
        return .typedFallback(reason: fallbackReason)
    }

    func typeGoalCommand(
        _ command: String, into sessionID: SessionID,
        deadline: TimeInterval = CockpitSessionInputs.goalDeadline,
        waitsOnDialog: Bool = true, stillWanted: (() -> Bool)? = nil,
    ) async throws {
        try await typeWhenFree(
            command, into: sessionID, deadline: deadline, waitsOnDialog: waitsOnDialog, stillWanted: stillWanted,
        )
    }

    /// Delivers a goal or message over the session channel/protocol when available, else marked fallback.
    func deliverSessionInput(_ text: String, kind: SessionInputKind, to session: WorkspaceSession) async {
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit() else { return }
        if kind == .message, session.isClaudeSession, await relayedOverOwnChannel(text, to: session) {
            return
        }
        guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else { return }
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        do {
            guard let fallback = try await executeSessionInput(
                text, kind: kind, to: session, label: label, permit: permit,
            ) else { return }
            await recordSessionInputOutcome(kind, text: text, label: label, session: session, fallback: fallback)
        } catch {
            let reason = error.localizedDescription
            CockpitOrchestrationLog.logger.error(
                "\(kind.rawValue, privacy: .public) for \(label, privacy: .public) failed: \(reason, privacy: .public)",
            )
            await noteSessionInput(kind.failureNote(label: label, reason: reason), session: session, failed: true)
        }
    }

    /// Returns `nil` when already delivered and noted over a non-typing channel, `""` for non-fallback
    /// goal delivery, or the fallback reason when typed.
    private func executeSessionInput(
        _ text: String, kind: SessionInputKind, to session: WorkspaceSession,
        label: String, permit: CockpitGlobalStopPermit,
    ) async throws -> String? {
        if kind == .goal {
            let delivery = try await setSessionGoal(text, in: session)
            if case let .heldByTile(error) = delivery {
                throw error
            }
            return delivery.fallbackReason ?? ""
        }
        let marked = SessionInputSender.orchestrator.typed(text, claude: session.isClaudeSession)
        let fallbackReason: String
        if !session.isClaudeSession, !session.isOpenCodeSession, !session.isAntigravitySession {
            switch try await deliverCodexSessionMessage(marked, to: session, permit: permit) {
            case let .accepted(turnID):
                let note = String(
                    localized: "Nachricht an \(label) über App-Server zugestellt (Turn \(turnID)).", bundle: .main,
                )
                await noteSessionInput(note, session: session, reached: true)
                return nil
            case let .fallback(reason):
                noteCodexTypedFallback(context: "session_input", session: session, reason: reason)
                fallbackReason = reason
            }
        } else {
            fallbackReason = session.isClaudeSession
                ? "Claude-Sitzungskanal nicht verfügbar" : "kein Sitzungskanal verfügbar"
            ClaudeGoalChannel.logFallback(action: "session_message", session: session, reason: fallbackReason)
        }
        try await typeWhenFree(marked, into: session.id)
        return fallbackReason
    }

    func confirmGoal(
        _ goal: String, in session: WorkspaceSession, stillWanted: (() -> Bool)? = nil, strict: Bool = false,
    ) async -> Bool {
        let until = Date().addingTimeInterval(CockpitSessionInputs.confirmation)
        let session = workspaceSessions.first { $0.id == session.id && $0.threadID == session.threadID } ?? session
        while Date() < until {
            guard !Task.isCancelled, stillWanted?() ?? true else { return false }
            if await goalIsActive(goal, in: session, strict: strict) {
                return stillWanted?() ?? true
            }
            try? await Task.sleep(for: .seconds(5))
        }
        return false
    }

    private func goalIsActive(_ goal: String, in session: WorkspaceSession, strict: Bool) async -> Bool {
        if session.isAntigravitySession {
            guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
                  let shown = CockpitSessionAgentModes.shared.activeGoal(for: session.id) else { return false }
            return strict ? CockpitSessionInputs.exactGoal(shown, goal) : CockpitSessionInputs.sameGoal(shown, goal)
        }
        guard let threadID = session.threadID else { return false }
        if session.isClaudeSession {
            guard let transcript = try? await readClaudeGoalTranscript(session),
                  transcript.hasActiveGoal, !transcript.isGoalPaused, !transcript.isUsageLimited,
                  let shown = transcript.goalCondition else { return false }
            return strict ? CockpitSessionInputs.exactGoal(shown, goal) : CockpitSessionInputs.sameGoal(shown, goal)
        }
        guard let sessionCommands,
              let shown = try? await sessionCommands.readThreadGoal(accountID: session.accountID, threadID: threadID),
              shown.state == .active else { return false }
        return strict ? CockpitSessionInputs.exactGoal(shown.objective, goal)
            : CockpitSessionInputs.sameGoal(shown.objective, goal)
    }
}
