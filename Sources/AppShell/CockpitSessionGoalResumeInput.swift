import CodexAPI
import Foundation
import ProjectFeature
import SessionFeature

enum SessionGoalResumeInputFailure: String, Error, LocalizedError {
    case authorizationChanged, surfaceNotReady, nativeIdleUnavailable, recentTyping, queuedInput
    case questionPending, dialogOpen, instructionPending, composerNotEmpty
    case goalChanged, nativeTurnActive, processChanged, manualInputChanged, effectFenceUnavailable
    case promptPreflightFailed, promptConfirmationRefused

    var errorDescription: String? {
        "GOAL_RESUME_INPUT_UNAVAILABLE: \(rawValue)."
    }
}

/// Constructed only before calling the terminal writer; never wrap a send or its confirmation.
struct SessionGoalResumeUnsent: LocalizedError {
    let reason: SessionGoalResumeInputFailure

    var errorDescription: String? {
        "GOAL_RESUME_NOT_SENT: \(reason.rawValue)."
    }
}

/// This is a native command, not a prompt or a replacement goal. Only the explicit public
/// resume port calls it, while holding the tile's typing lock and its durable opening fence.
enum SessionGoalResumeInput {
    static let command = "/goal resume"
    /// Measured on codex-cli 0.174.0 (TC#268 P7, 06.12.2026): a retained CLI owns the thread writer,
    /// so a second app-server client is refused with `already has an active writer`; typing stays marked.
    static let fallbackReason = "gehaltener Codex-CLI-Prozess besitzt den Thread-Writer"

    @MainActor
    static func confirmOnce(
        _ confirmation: @MainActor (@escaping @MainActor () -> Void) async throws -> Bool,
    ) async throws -> Bool {
        var attempted = false
        do {
            let confirmed = try await confirmation { attempted = true }
            guard confirmed || attempted else { throw SessionGoalResumeInputFailure.promptConfirmationRefused }
            return confirmed
        } catch {
            // Only the synchronous writer hook proves an attempt. Picker `false` alone cannot.
            guard !attempted else { throw error }
            throw SessionGoalResumeUnsent(reason: (error as? SessionGoalResumeInputFailure) ?? .promptPreflightFailed)
        }
    }

    @MainActor
    static func sendOnce(
        prepareEffect: (@Sendable () async throws -> Void)?,
        validate: @MainActor () throws -> Void, send: @MainActor () throws -> Void,
        beforeSubmit: @MainActor () async throws -> Void = {}, submit: @MainActor () throws -> Void = {},
    ) async throws {
        do {
            try await prepareEffect?()
            try validate()
        } catch {
            throw SessionGoalResumeUnsent(reason: (error as? SessionGoalResumeInputFailure) ?? .effectFenceUnavailable)
        }
        do {
            // A throwing writer may already have queued bytes. Its failure must remain uncertain.
            try send()
            try await beforeSubmit()
            try submit()
        } catch let failure as SessionGoalResumeUnsent {
            // Once the writer was called, even a nested preflight cannot prove no input effect.
            throw failure.reason
        }
    }

    /// Hidden renderers replay asynchronously. Elapsed time alone never proves a current screen.
    /// The port has no readiness event: poll within the bound and fail closed; prefer that event
    /// if the terminal port later exposes one.
    @MainActor
    static func waitForLiveSurface(
        timeout: Duration = .seconds(5), current: @MainActor () -> Bool, isLive: @MainActor () -> Bool,
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            guard current() else { throw SessionGoalResumeInputFailure.authorizationChanged }
            if isLive() {
                return
            }
            guard clock.now < deadline else { throw SessionGoalResumeInputFailure.surfaceNotReady }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(50))))
        }
    }

    /// A retained CLI process owns its thread writer. Goal mutations must then travel through
    /// that exact terminal, otherwise a second app-server client is rejected as an active writer.
    static func usesRetainedTerminalWriter(lifecycleIsRunning: Bool, hasRetainedProcess: Bool) -> Bool {
        lifecycleIsRunning && hasRetainedProcess
    }

    static func hasNativeIdleEvidence(_ snapshot: CodexNativeWaitingSnapshot?) -> Bool {
        guard let snapshot else { return false }
        // A retained CLI owns the writer, so a separate app-server read may say `notLoaded`.
        // Its rollout must then prove an ended turn; an active turn or missing evidence fails
        // closed. The live empty composer and native active-turn checks are also required.
        let idle = snapshot.nativeThreadStatus == .idle || snapshot.nativeThreadStatus == .notLoaded
        return idle && snapshot.hasTurnActivityEvidence
            && snapshot.activeTurnID == nil && snapshot.pending == nil
            && snapshot.pendingAsyncQuestions.isEmpty && snapshot.liveAsyncQuestions.isEmpty
    }

    /// A retained CLI can own a thread that the separate read client has not loaded. In that
    /// case its own status line is a narrower proof than a missing app-server question read.
    /// The caller still requires the original process, empty composer, exact Goal and a
    /// separate native no-active-turn read immediately before sending one command.
    static func hasResumeFooter(_ screen: String, goal: CodexThreadGoalSnapshot) -> Bool {
        let suffix: String
        switch goal.state {
        case .usageLimited: suffix = "Goal hit usage limits (/goal resume)"
        case .blocked: suffix = "Goal stalled (/goal resume)"
        default: return false
        }
        return screen.split(separator: "\n").suffix(4).contains {
            $0.trimmingCharacters(in: .whitespaces).hasSuffix(suffix)
        }
    }

    static func isIdleComposer(full: String, typed: String) -> Bool {
        composerLines(full: full, typed: typed)?.allSatisfy(\.isEmpty) == true
    }

    static func hasPendingCommand(full: String, typed: String) -> Bool {
        // A second row, including an empty trailing input row, is not our single-line paste.
        composerLines(full: full, typed: typed) == [command]
    }

    private static func composerLines(full: String, typed: String) -> [String]? {
        let lines = full.components(separatedBy: "\n")
        let typedLines = typed.components(separatedBy: "\n")
        guard WorkerInputReadiness.isReady(full), !ClaudeDialogGuard.isOpen(screen: full),
              !full.localizedCaseInsensitiveContains("queued message"),
              !full.contains("Reconnect failed"),
              !["-- INSERT --", "-- NORMAL --", "-- VISUAL --"].contains(where: full.contains),
              lines.count == typedLines.count, let rows = TerminalInputEditGate.inputRows(in: lines)
        else { return nil }
        // Inspect real, non-dim cells: text equal to a placeholder is still a user draft.
        return rows.map { row in
            var text = typedLines[row].trimmingCharacters(in: .whitespaces)
            if row == rows.lowerBound, text.first == "›" || text.first == "❯" {
                text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            return text
        }
    }
}

extension CockpitRootView {
    func resumeOriginalGoalOnce(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        expectedGoal: CodexThreadGoalSnapshot, current: @escaping @MainActor @Sendable () -> Bool,
        authorizeEffect: (@Sendable () async throws -> Void)? = nil,
        beforeInput: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> Bool {
        guard let thread = session.threadID, let commands = sessionCommands else { return false }
        let wasActive = runtime.lifecycle.isSurfaceActive
        runtime.lifecycle.setSurfaceActive(true)
        defer {
            if !wasActive, runtime.attachedOwnerID == nil {
                runtime.lifecycle.setSurfaceActive(false)
            }
        }
        try await SessionGoalResumeInput.waitForLiveSurface(
            current: current, isLive: { runtime.lifecycle.showsLiveScreen },
        )
        if GoalResumePrompt.isAwaitingResumeConfirmation(runtime.lifecycle.liveScreenText) {
            // The explicit action already carries the user's exact Goal and current binding.
            // Automatic restart recovery has a manual-pause fence and must not own this input.
            let authorizePrompt: @Sendable () async throws -> Void = {
                try await authorizeEffect?()
                do { try await beforeInput?() } catch {
                    throw SessionGoalResumeInputFailure.effectFenceUnavailable
                }
            }
            return try await SessionGoalResumeInput.confirmOnce { beforeSend in
                try await waitForGoalResumePrompt(
                    session, runtime: runtime, expectedGoal: expectedGoal, current: current,
                    authorizeEffect: authorizePrompt, beforeSend: beforeSend,
                )
            }
        }
        return try await sendOriginalGoalResumeOnce(
            session, thread: thread, commands: commands, runtime: runtime, expectedGoal: expectedGoal,
            current: current, authorizeEffect: authorizeEffect, beforeInput: beforeInput,
        )
    }

    private func sendOriginalGoalResumeOnce(
        _ session: WorkspaceSession, thread: String, commands: SessionCommandCoordinator,
        runtime: WorkspaceSessionRuntime, expectedGoal: CodexThreadGoalSnapshot,
        current: @escaping @MainActor @Sendable () -> Bool,
        authorizeEffect: (@Sendable () async throws -> Void)?,
        beforeInput: (@Sendable () async throws -> Void)?,
    ) async throws -> Bool {
        await readNativeQuestion(session, commands: commands)
        let retainedProcess = runtime.lifecycle.existingProcessIdentity
        let inputGeneration = runtime.lifecycle.userInputGeneration
        try requireGoalResumeInput(session, runtime: runtime, goal: expectedGoal, current: current)
        try await requireOriginalResumeGoal(expectedGoal, session: session, thread: thread, commands: commands)
        try requireGoalResumeInput(session, runtime: runtime, goal: expectedGoal, current: current)
        try await authorizeEffect?()
        let validate: @MainActor (Bool) throws -> Void = { pendingCommand in
            guard retainedProcess != nil, runtime.lifecycle.existingProcessIdentity == retainedProcess
            else { throw SessionGoalResumeInputFailure.processChanged }
            guard runtime.lifecycle.userInputGeneration == inputGeneration
            else { throw SessionGoalResumeInputFailure.manualInputChanged }
            try requireGoalResumeInput(
                session, runtime: runtime, goal: expectedGoal, current: current, pendingCommand: pendingCommand,
            )
        }
        try await SessionGoalResumeInput.sendOnce(prepareEffect: beforeInput, validate: { try validate(false) }, send: {
            ClaudeGoalChannel.logFallback(
                action: "codex_goal_resume", session: session, reason: SessionGoalResumeInput.fallbackReason,
            )
            try runtime.lifecycle.sendPastedText(SessionGoalResumeInput.command)
        }, beforeSubmit: {
            // Reuse the paste/Return separation from the existing terminal input paths.
            try await Task.sleep(for: .milliseconds(400))
            try await authorizeEffect?()
            await readNativeQuestion(session, commands: commands)
            try await requireOriginalResumeGoal(expectedGoal, session: session, thread: thread, commands: commands)
            try validate(true)
        }, submit: {
            try runtime.lifecycle.send(Data("\r".utf8))
        })
        return true
    }

    private func requireOriginalResumeGoal(
        _ goal: CodexThreadGoalSnapshot, session: WorkspaceSession, thread: String,
        commands: SessionCommandCoordinator,
    ) async throws {
        guard try await commands.readThreadGoal(accountID: session.accountID, threadID: thread) == goal
        else { throw SessionGoalResumeInputFailure.goalChanged }
        guard try await !commands.nativeTurnIsActive(accountID: session.accountID, threadID: thread)
        else { throw SessionGoalResumeInputFailure.nativeTurnActive }
        guard try await commands.readThreadGoal(accountID: session.accountID, threadID: thread) == goal
        else { throw SessionGoalResumeInputFailure.goalChanged }
    }

    private func requireGoalResumeInput(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        goal: CodexThreadGoalSnapshot, current: @MainActor () -> Bool,
        pendingCommand: Bool = false,
    ) throws {
        guard current() else { throw SessionGoalResumeInputFailure.authorizationChanged }
        guard runtime.lifecycle.showsLiveScreen else { throw SessionGoalResumeInputFailure.surfaceNotReady }
        let waiting = CockpitNativeQuestions.entry(for: session, runtime: runtime)?.snapshot
        let nativeIdle = SessionGoalResumeInput.hasNativeIdleEvidence(waiting)
        let status = waiting?.nativeThreadStatus
        let statusAllowsTerminal = status == nil || status == .unknown || status == .notLoaded || status == .idle
        let terminalIdle = statusAllowsTerminal
            && (waiting == nil || waiting?.threadID == session.threadID)
            && (waiting.map {
                $0.activeTurnID == nil && $0.pending == nil
                    && $0.pendingAsyncQuestions.isEmpty && $0.liveAsyncQuestions.isEmpty
            } ?? true)
            && SessionGoalResumeInput.hasResumeFooter(runtime.lifecycle.liveScreenText, goal: goal)
        guard nativeIdle || terminalIdle else { throw SessionGoalResumeInputFailure.nativeIdleUnavailable }
        guard !ClaudeUserInput.typedRecently(runtime.lifecycle.lastUserKeystroke)
        else { throw SessionGoalResumeInputFailure.recentTyping }
        guard ClaudeUnsentMessages.pending[session.id] == nil,
              CockpitWorkerLinks.shared.queuedInputs[session.id, default: []].isEmpty,
              !CockpitWorkerLinks.shared.deliveringInputs.contains(session.id)
        else { throw SessionGoalResumeInputFailure.queuedInput }
        guard !questionCenter.all.contains(where: { $0.sessionID == session.id }),
              !ClaudeActivityMonitor.shared.asksInProse(session.id)
        else { throw SessionGoalResumeInputFailure.questionPending }
        guard !ClaudeDialogGuard.isOpen(session.id, screen: runtime.lifecycle.liveScreenText)
        else { throw SessionGoalResumeInputFailure.dialogOpen }
        guard !NativeInstructionJournal.shared.records.values.contains(where: {
            $0.receipt.target.sessionID == session.id
                && [.waiting, .sending, .submitted, .unknown].contains($0.receipt.phase)
        }) else { throw SessionGoalResumeInputFailure.instructionPending }
        let full = runtime.lifecycle.liveScreenText, typed = runtime.lifecycle.liveTypedScreenText
        guard pendingCommand
            ? SessionGoalResumeInput.hasPendingCommand(full: full, typed: typed)
            : SessionGoalResumeInput.isIdleComposer(full: full, typed: typed)
        else { throw SessionGoalResumeInputFailure.composerNotEmpty }
    }
}
