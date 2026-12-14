import ClaudeCLIAdapter
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    /// Puts a Claude Code session under the coordinator: its state is read from the transcript
    /// and messages are typed into its terminal, so the running session keeps going untouched.
    func superviseClaudeSession(_ session: WorkspaceSession, selecting: Bool) async {
        guard let controller = orchestration, let threadID = session.threadID else { return }
        installClaudeSender()
        installClaudeAutomaticModel()
        let context = OrchestrationSessionContext(
            identity: .init(
                accountID: session.accountID, projectID: session.projectID, sessionID: session.id,
                threadID: threadID, runtimeIdentifier: Self.claudeRuntimeIdentifier(threadID),
            ),
            title: session.session, workingDirectory: URL(fileURLWithPath: session.path),
            model: .init(model: session.model, reasoningEffort: session.reasoning),
            permissions: session.permissions,
            usesTerminalInput: true,
        )
        await ClaudeOrchestrationWorkers.shared.attach(
            context,
            configurationDirectory: ClaudeAccountsController.shared.configurationDirectory(for: session.accountID),
        )
        await registerManagedContext(
            context,
            session: session,
            threadID: threadID,
            selecting: selecting,
            controller: controller,
        )
    }

    /// The coordinator's runtime for a Claude session: its transcript thread, not a CLI process.
    static func claudeRuntimeIdentifier(_ threadID: String) -> String {
        "claude-\(threadID)"
    }

    /// The runtime the coordinator supervises a session through: a Claude lead by its thread, never by
    /// a Codex CLI process (`codexCLI`); comparing a Claude lead with the latter refused every iPhone
    /// message to it as "Nicht mehr offen" (13.10.2026).
    static func supervisedRuntimeIdentifier(_ session: WorkspaceSession, codexCLI: String?) -> String? {
        session.isClaudeSession ? session.threadID.map(claudeRuntimeIdentifier) : codexCLI
    }

    /// After a restart, Claude sessions the coordinator supervised are attached again.
    func resumeClaudeSupervision(_ session: WorkspaceSession) async {
        guard orchestration?.state.tasks.contains(where: {
            !$0.isArchived && $0.responsibleSession?.sessionID == session.id
        }) == true else { return }
        await superviseClaudeSession(session, selecting: false)
    }

    private func installClaudeSender() {
        let root = self
        Task {
            // The user's own reply waits for the session's input to be free instead of failing
            // with "kam nicht an"; automatic deliveries fail at once as before.
            await ClaudeOrchestrationWorkers.shared.setSender { sessionID, text, isUserReply, decisionID in
                try await root.typeFromCoordinator(
                    text, into: sessionID, isUserReply: isUserReply, decisionID: decisionID,
                )
            }
        }
    }

    /// The user's own reply goes over the user channel, whose record the supervision reads like a typed turn
    /// (measured TC#272), else it waits for a free input, noted (`relayedUserReply`). An automatic delivery
    /// fails at once when the tile is busy, as the coordinator holds its evaluation; it stays typed, marked as
    /// the orchestrator's (ADR 0027), as the reply after another name's peer record is not read (measured too).
    func typeFromCoordinator(
        _ text: String, into sessionID: SessionID, isUserReply: Bool, decisionID: UUID,
    ) async throws {
        let instructionID = "decision:\(decisionID.uuidString)"
        if isUserReply {
            guard try await !relayedUserReply(text, to: sessionID) else { return }
            try await typeWhenFree(
                text, into: sessionID, deadline: CockpitSessionInputs.answerDeadline, instructionID: instructionID,
            )
        } else {
            let marked = SessionInputSender.orchestrator.typed(text, claude: true)
            try await typeAnswer(
                marked, into: sessionID, conditions: .init(instructionID: instructionID, lockUntil: .distantPast),
            )
        }
    }

    /// Pasted as one block, then confirmed like the user pressing Return; a Cockpit message still in the
    /// input box goes first. `conditions` bound the lock wait and say, with the lock held and before every
    /// Return, whether the input may still go in (see `TypingConditions`).
    static func typeIntoClaude(
        _ text: String,
        sessionID: SessionID,
        store: WorkspaceSessionRuntimeStore,
        submissionConfirmed: (@MainActor () async throws -> Bool)? = nil,
        conditions: TypingConditions = .init(),
    ) async throws {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let check: @MainActor () async throws -> Void = {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            // F-A: an OpenCode tile's terminal never takes the Cockpit's typing, also after a runtime switch.
            if let tile = store.runtime(for: sessionID), OpenCodeSessionSupport.isOpenCodeAccount(tile.accountID) {
                throw SessionInputNotReady()
            }
            try await conditions.check?()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        }
        try await CockpitTypingLock.run(sessionID, until: conditions.lockUntil) {
            try await check()
            if let runtime = store.runtime(for: sessionID), ClaudeAccountsController.shared.isAPI(runtime.accountID) {
                var apiConditions = conditions
                apiConditions.check = check
                try await CockpitClaudeAPIInput.send(
                    text, runtime: runtime, store: store, submissionConfirmed: submissionConfirmed,
                    conditions: apiConditions,
                )
                return
            }
            try await typeIntoClaudeHoldingLock(
                text, sessionID: sessionID, store: store, submissionConfirmed: submissionConfirmed,
                check: check, beforeInput: conditions.beforeInput,
                finalCheck: conditions.finalCheck,
                afterSuccessfulPaste: conditions.afterSuccessfulPaste, willSendBytes: conditions.willSendBytes,
                requiresSubmissionProof: conditions.requiresSubmissionProof,
            )
        }
    }

    private static func typeIntoClaudeHoldingLock(
        _ text: String, sessionID: SessionID, store: WorkspaceSessionRuntimeStore,
        submissionConfirmed: (@MainActor () async throws -> Bool)?, check: (@MainActor () async throws -> Void)?,
        beforeInput: (@MainActor () async throws -> Void)?,
        finalCheck: (@MainActor () async throws -> Void)?,
        afterSuccessfulPaste: (@MainActor (TerminalLifecycleController) throws -> Void)?,
        willSendBytes: (@MainActor () -> Void)? = nil, requiresSubmissionProof: Bool = false,
    ) async throws {
        guard let lifecycle = store.runtime(for: sessionID)?.lifecycle, lifecycle.isRunning else {
            throw OrchestrationError.unavailable
        }
        guard try await submissionConfirmed?() != true else { return }
        guard !ClaudeDialogGuard.isOpen(sessionID, screen: lifecycle.liveScreenText) else {
            throw ClaudeDialogOpenError()
        }
        // Claude's dim prompt suggestion is nobody's text: no draft holding the input back, no paste of
        // the Cockpit's ("ja" starts "ja, mach das"), and Return does not send it; it is read without it.
        guard !ClaudeUserInput.isBusy(
            lastKey: lifecycle.lastUserKeystroke, screen: lifecycle.liveInputScreenText,
            own: ClaudeUnsentMessages.pending[sessionID] ?? text,
        ) else { throw ClaudeUserTypingError() }
        if let earlier = ClaudeUnsentMessages.pending[sessionID], earlier != text,
           ClaudeInputBox.contains(earlier, in: lifecycle.liveInputScreenText) {
            guard beforeInput == nil else { throw SessionInputNotReady() }
            try await confirm(earlier, sessionID: sessionID, lifecycle: lifecycle, check: check, finalCheck: finalCheck)
        }
        let alreadyPasted = ClaudeUnsentMessages.pending[sessionID] == text
            && ClaudeUnsentMessages.processes[sessionID] == lifecycle.processIdentifier
        if !alreadyPasted, !ClaudeInputBox.contains(text, in: lifecycle.liveInputScreenText) {
            try await pasteOwn(
                text, lifecycle: lifecycle, check: check, beforeInput: beforeInput, finalCheck: finalCheck,
                willSendBytes: willSendBytes, afterSuccessfulPaste: afterSuccessfulPaste,
            )
            ClaudeUnsentMessages.ownPastes[sessionID] = .init(
                text: text, process: lifecycle.processIdentifier, generation: lifecycle.userInputGeneration,
            )
        } else if !alreadyPasted {
            ClaudeUnsentMessages.ownPastes[sessionID] = nil // The user's equal draft, not the Cockpit's paste.
        }
        do {
            try await confirm(
                text, sessionID: sessionID, lifecycle: lifecycle, submissionConfirmed: submissionConfirmed,
                check: check, beforeInput: beforeInput, finalCheck: finalCheck, willSendBytes: willSendBytes,
                requiresSubmissionProof: requiresSubmissionProof,
            )
        } catch let error as SessionInputNotWanted {
            await forgetUnwanted(text, sessionID: sessionID, lifecycle: lifecycle)
            throw error
        }
    }

    private static func forgetUnwanted(
        _ text: String, sessionID: SessionID, lifecycle: TerminalLifecycleController, truncated: Bool = false,
    ) async {
        guard ClaudeUnsentMessages.pending[sessionID] == text else { return }
        ClaudeUnsentMessages.clear(sessionID)
        guard let own = ClaudeUnsentMessages.ownPastes.removeValue(forKey: sessionID), own.text == text,
              own.process == lifecycle.processIdentifier, let generation = own.generation,
              lifecycle.userInputGeneration == generation else { return }
        await removeUnwantedOwnPaste(text, lifecycle: lifecycle, truncated: truncated)
    }

    /// The Cockpit's own paste whose question changed meanwhile leaves the input line again; left there,
    /// later inputs took it for the user's draft and waited (Rosenhof lead, 25.10.2026). Only exactly that
    /// text, never beside the user's words, after a manual edit or while the user types. A later paste
    /// cancels the clear's re-check rounds (`SwiftTermSession.sendPastedText`); the typing lock stays
    /// held until the line shows empty (at most 1.5 s), so the next delivery never takes it for its own.
    private static func removeUnwantedOwnPaste(
        _ text: String, lifecycle: TerminalLifecycleController, truncated: Bool = false,
    ) async {
        let matches = truncated
            ? ClaudeInputBox.holdsTruncatedOwnPaste(text, in: lifecycle.liveInputScreenText)
            : ClaudeInputBox.holdsOnly(text, in: lifecycle.liveInputScreenText)
        guard !ClaudeUserInput.typedRecently(lifecycle.lastUserKeystroke), matches else { return }
        var cleared = lifecycle.performInputEdit(.clearInput)
        if cleared {
            for _ in 0 ..< 15 where ClaudeInputBox.draft(in: lifecycle.liveInputScreenText) != nil {
                try? await Task.sleep(for: .milliseconds(100))
            }
            cleared = ClaudeInputBox.draft(in: lifecycle.liveInputScreenText) == nil
        }
        CockpitOrchestrationLog.logger.notice("unwanted own paste removed: \(cleared, privacy: .public)")
    }

    private static func pasteOwn(
        _ text: String, lifecycle: TerminalLifecycleController,
        check: (@MainActor () async throws -> Void)?, beforeInput: (@MainActor () async throws -> Void)?,
        finalCheck: (@MainActor () async throws -> Void)?, willSendBytes: (@MainActor () -> Void)?,
        afterSuccessfulPaste: (@MainActor (TerminalLifecycleController) throws -> Void)?,
    ) async throws {
        // Confirming an earlier message took time; the tile may have started working since.
        try await check?()
        try await beforeInput?()
        try await check?()
        try await finalCheck?()
        willSendBytes?()
        try lifecycle.sendPastedText(text)
        try afterSuccessfulPaste?(lifecycle)
    }

    /// Claude may still be taking the paste or loading a resumed conversation (minutes under load) and
    /// swallow an early Return; confirm until the text is gone, or proven (`CockpitFirstBriefSubmission`).
    private static func confirm(
        _ text: String, sessionID: SessionID, lifecycle: TerminalLifecycleController,
        submissionConfirmed: (@MainActor () async throws -> Bool)? = nil,
        check: (@MainActor () async throws -> Void)? = nil,
        beforeInput: (@MainActor () async throws -> Void)? = nil,
        finalCheck: (@MainActor () async throws -> Void)? = nil,
        willSendBytes: (@MainActor () -> Void)? = nil, requiresSubmissionProof: Bool = false,
    ) async throws {
        ClaudeUnsentMessages.pending[sessionID] = text
        ClaudeUnsentMessages.processes[sessionID] = lifecycle.processIdentifier
        var pasteGate = ClaudeInputBox.PasteCompletenessGate()
        for attempt in 0 ..< 90 {
            try await Task.sleep(for: .milliseconds(attempt == 0 ? 400 : 2200 + min(attempt, 10) * 150))
            guard lifecycle.isRunning else { throw OrchestrationError.unavailable }
            if try await submissionConfirmed?() == true {
                ClaudeUnsentMessages.clear(sessionID)
                return
            }
            if ClaudeDialogGuard.isOpen(sessionID, screen: lifecycle.liveScreenText)
                || ClaudeUserInput.typedRecently(lifecycle.lastUserKeystroke) {
                continue
            }
            do {
                try await check?()
                try await beforeInput?()
                try await check?()
            } catch is SessionInputNotReady { continue }
            let screen = lifecycle.liveInputScreenText
            guard ClaudeInputBox.draft(in: screen) != nil
                || !requiresSubmissionProof && ClaudeInputBox.hasSubmitted(in: screen),
                try await pasteIsComplete(
                    text, screen: screen, required: requiresSubmissionProof, gate: &pasteGate,
                    attempt: attempt, sessionID: sessionID, lifecycle: lifecycle,
                ) else { continue }
            try await finalCheck?()
            willSendBytes?()
            try lifecycle.send(Data("\r".utf8))
            try await Task.sleep(for: .milliseconds(800))
            let proven = try await submissionConfirmed?()
            if submitted(
                proven: proven, screen: lifecycle.liveInputScreenText, fenced: beforeInput != nil,
                requiresProof: requiresSubmissionProof,
            ) {
                ClaudeUnsentMessages.clear(sessionID)
                return
            }
        }
        throw ClaudeMigrationError("Die Eingabe wurde noch nicht bestätigt; der Auftrag bleibt in der Warteschlange.")
    }

    private static func pasteIsComplete(
        _ text: String, screen: String, required: Bool, gate: inout ClaudeInputBox.PasteCompletenessGate,
        attempt: Int, sessionID: SessionID, lifecycle: TerminalLifecycleController,
    ) async throws -> Bool {
        guard required else { return true }
        switch gate.evaluate(text: text, screen: screen, attempt: attempt) {
        case .complete: return true
        case .wait: return false
        case .truncated:
            await forgetUnwanted(text, sessionID: sessionID, lifecycle: lifecycle, truncated: true)
            throw ClaudeMigrationError(
                "Getippter Erstauftrag unvollständig im Eingabefeld (gekürzt); Worker nicht gestartet.",
            )
        }
    }
}
