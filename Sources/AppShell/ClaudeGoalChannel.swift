import ClaudeCLIAdapter
import CoreDomain
import Foundation
import SessionFeature
import TerminalAPI

/// The session is not provably ready for input yet (a Claude tile out of view); wait.
struct SessionInputNotReady: LocalizedError {
    var errorDescription: String? {
        String(localized: "Die Session ist noch nicht bereit für eine Eingabe.", bundle: .main)
    }
}

/// Sent over the tile's socket without proof of arrival; typing it as well could answer twice.
struct SessionInputUndelivered: LocalizedError {
    var errorDescription: String? {
        String(localized: "Die Antwort wurde gesendet, aber in der Session nicht bestätigt.", bundle: .main)
    }
}

/// What was to be typed is no longer wanted, e.g. its question was answered meanwhile. A caller that knows
/// why names it (`limitSwitchCheck`); the switch journal and its notice then say that instead.
struct SessionInputNotWanted: LocalizedError {
    var reason: String?

    var errorDescription: String? {
        reason ?? String(localized: "Die Eingabe wird nicht mehr gebraucht.", bundle: .main)
    }
}

/// Outcome of attempting a Claude `--resume <id> -- '<command>'` goal relaunch (TC#268 P7).
enum ClaudeGoalRelaunchOutcome: Equatable {
    case relaunched
    case blocked
    case fallback(String)
}

/// Non-typing goal channel for Claude 2.1.337 (TC#268 P7, measured 06.12.2026): `--resume -- '/goal …'`
/// (0.90 s) and `--resume -- '/goal clear'` (0.68 s) skip the composer; unsafe states use marked fallbacks.
enum ClaudeGoalChannel {
    struct RelaunchConditions: Equatable {
        var isAPI: Bool
        var isRemote: Bool
        var hasConversation: Bool
        var hasTranscript: Bool
        var validCommand: Bool
        var pinsProcess: Bool
        var switchInFlight: Bool
        var dialogOpen: Bool
        var userBusy: Bool
        var hasBackgroundWork: Bool
        var working: Bool
        var allowsInterrupt: Bool
    }

    static func isValidCommand(_ command: String) -> Bool {
        !command.isEmpty && !command.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    static func relaunchFallbackReason(_ cond: RelaunchConditions) -> String? {
        [
            (cond.isAPI, "Claude-API-Kachel nutzt kein CLI---resume"),
            (cond.isRemote, "Remote-Kachel nutzt markierten Fallback"),
            (!cond.hasConversation, "keine Claude-Konversations-ID für --resume"),
            (!cond.validCommand, "Zielbefehl nicht als Startargument zulässig"),
            (cond.pinsProcess, "Aufrufer bindet den laufenden Prozess"),
            (cond.switchInFlight, "Laufzeitwechsel läuft gerade"),
            (!cond.hasTranscript, "kein lesbares Transkript für --resume"),
            (cond.dialogOpen, "Dialog in der Kachel offen"),
            (cond.userBusy, "Nutzer tippt oder Entwurf im Eingabefeld"),
            (cond.hasBackgroundWork, "Hintergrundaufgaben oder Subagenten laufen noch"),
            (cond.working && !cond.allowsInterrupt, "Kachel arbeitet im laufenden Zug"),
        ].first { $0.0 }?.1
    }

    /// Applies `command` as the `--` start argument of a local `--resume` config, or keeps a config
    /// whose `#284` start goal already carries the exact same command; refuses foreign `--` prompts.
    static func applyingCommand(
        _ command: String, to config: TerminalLaunchConfiguration,
    ) -> TerminalLaunchConfiguration? {
        guard isValidCommand(command), config.persistence?.remote == nil,
              config.arguments.contains("--resume")
        else { return nil }
        if ClaudeStartGoal.carries(command, arguments: config.arguments) {
            return (try? config.validate()) != nil ? config : nil
        }
        guard !config.arguments.contains("--") else { return nil }
        let updated = TerminalLaunchConfiguration(
            executable: config.executable, arguments: config.arguments + ["--", command],
            workingDirectory: config.workingDirectory, environment: config.environment,
            inheritsEnvironment: config.inheritsEnvironment, scrollbackLines: config.scrollbackLines,
        ).persisting(config.persistence)
        return (try? updated.validate()) != nil ? updated : nil
    }

    static func fallbackNote(_ reason: String) -> String {
        "getippt (Fallback): \(reason)"
    }

    @MainActor
    static func logFallback(action: String, session: WorkspaceSession, reason: String) {
        let message = "goal fallback (\(action)) \(session.project) \(session.id.rawValue): \(fallbackNote(reason))"
        CockpitOrchestrationLog.logger.notice("\(message, privacy: .public)")
    }
}

extension CockpitRootView {
    func relaunchClaudeWithGoalCommand(
        _ command: String, in session: WorkspaceSession, allowsInterrupt: Bool, transcript: ClaudeTranscript?,
        pinsProcess: Bool = false, stillWanted: (@MainActor () -> Bool)? = nil,
        onFailureBeforeRecovery: (@MainActor () -> Void)? = nil,
    ) async -> ClaudeGoalRelaunchOutcome {
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit(),
              !scopeStopped(session), stillWanted?() ?? true, claudeRelaunchMatches(session)
        else { return .blocked }
        if command != "/goal clear", CockpitAccountWorkReserve.shared.blocked[session.accountID] != nil {
            return .blocked
        }
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning else {
            return .fallback("Session läuft nicht")
        }
        let conversation = session.threadID.flatMap(UUID.init(uuidString:))
        let hasBackground = transcript.map { !$0.backgroundTaskStarts.isEmpty || !$0.subagentStarts.isEmpty } ?? false
        let conditions = ClaudeGoalChannel.RelaunchConditions(
            isAPI: ClaudeAccountsController.shared.isAPI(session.accountID), isRemote: false,
            hasConversation: conversation != nil, hasTranscript: transcript != nil,
            validCommand: ClaudeGoalChannel.isValidCommand(command), pinsProcess: pinsProcess,
            switchInFlight: CockpitClaudeMigration.inFlight.contains(session.id)
                || CockpitRuntimeSwitchTransactions.held.contains(session.id),
            dialogOpen: claudeDialogIsOpen(session.id), userBusy: claudeUserIsTyping(session.id),
            hasBackgroundWork: hasBackground,
            working: ClaudeActivityMonitor.shared.working.contains(session.id) || transcript?.isActive() == true,
            allowsInterrupt: allowsInterrupt,
        )
        if let reason = ClaudeGoalChannel.relaunchFallbackReason(conditions) {
            return .fallback(reason)
        }
        guard let conversation else { return .fallback("keine Claude-Konversations-ID für --resume") }
        return await executeGoalCommandRelaunch(
            command, session: session, conversation: conversation, runtime: runtime, permit: permit,
            allowsInterrupt: allowsInterrupt, stillWanted: stillWanted,
            onFailureBeforeRecovery: onFailureBeforeRecovery,
        )
    }

    private func executeGoalCommandRelaunch(
        _ command: String, session: WorkspaceSession, conversation: UUID, runtime: WorkspaceSessionRuntime,
        permit: CockpitGlobalStopPermit, allowsInterrupt: Bool, stillWanted: (@MainActor () -> Bool)?,
        onFailureBeforeRecovery: (@MainActor () -> Void)?,
    ) async -> ClaudeGoalRelaunchOutcome {
        let isClear = command == "/goal clear"
        var stopped = false
        defer {
            if isClear {
                runtime.lastResourceConfiguration = runtime.lastResourceConfiguration
                    .map(CockpitUnfulfillableGoals.withoutGoalClear)
            }
        }
        let authorize = goalRelaunchAuthorizer(session, isClear: isClear, permit: permit, stillWanted: stillWanted)
        do {
            try authorize()
            let base = try await restoredClaudeConfiguration(session, sessionID: conversation, canResume: true)
            guard base.persistence?.remote == nil else { return .fallback("Remote-Kachel nutzt markierten Fallback") }
            guard let config = ClaudeGoalChannel.applyingCommand(command, to: base) else {
                return .fallback("Startkonfiguration unterstützt --resume-Zielargument nicht")
            }
            try await swapClaudeProcessForGoal(
                session, runtime: runtime, config: config, allowsInterrupt: allowsInterrupt,
                stopped: { stopped = true }, stillWanted: stillWanted, authorize: authorize,
            )
            let id = session.id.rawValue
            CockpitOrchestrationLog.logger.notice(
                "claude goal via --resume in \(session.project, privacy: .public) (\(id, privacy: .public))",
            )
            return .relaunched
        } catch {
            onFailureBeforeRecovery?()
            if stopped {
                await recoverClaudeAfterFailedGoalRelaunch(session, isClear: isClear, permit: permit)
            }
            guard WatchdogSlashFallback.allowsTypedFallback(
                error: error, permitCurrent: CockpitGlobalStopPolicy.shared.isCurrent(permit),
                scopeStopped: scopeStopped(session),
                reserveBlocked: !isClear && CockpitAccountWorkReserve.shared.blocked[session.accountID] != nil,
            ), stillWanted?() ?? true else { return .blocked }
            return .fallback("Relaunch nicht möglich (\(error.localizedDescription))")
        }
    }

    private func goalRelaunchAuthorizer(
        _ session: WorkspaceSession, isClear: Bool, permit: CockpitGlobalStopPermit,
        stillWanted: (@MainActor () -> Bool)?,
    ) -> @MainActor @Sendable () throws -> Void {
        {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try CockpitScopeStopLatch.shared.requireAllowed(session: session.id, project: session.projectID)
            if !isClear {
                try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
            }
            guard !Task.isCancelled, stillWanted?() ?? true, claudeRelaunchMatches(session) else {
                throw SessionInputNotWanted()
            }
        }
    }

    private func swapClaudeProcessForGoal(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime, config: TerminalLaunchConfiguration,
        allowsInterrupt: Bool, stopped: @escaping @MainActor () -> Void, stillWanted: (@MainActor () -> Bool)?,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        let originalPID = runtime.lifecycle.processIdentifier
        try await CockpitTypingLock.run(session.id, until: Date().addingTimeInterval(30)) {
            try authorize()
            guard runtimeStore.runtime(for: session.id) === runtime, runtime.lifecycle.isRunning,
                  runtime.lifecycle.processIdentifier == originalPID,
                  !CockpitClaudeMigration.inFlight.contains(session.id),
                  !CockpitRuntimeSwitchTransactions.held.contains(session.id),
                  allowsInterrupt || !ClaudeActivityMonitor.shared.working.contains(session.id),
                  !claudeDialogIsOpen(session.id), !claudeUserIsTyping(session.id)
            else { throw SessionInputNotReady() }
            stopped()
            try await runtime.lifecycle.stop()
            ClaudeUsageBridge.clearStatusLine(forTile: session.id.rawValue)
            try await startRestoredClaudeRuntime(
                session.restoredClaudeSession(), runtime: runtime, configuration: config,
                stillWanted: { _ in (stillWanted?() ?? true) && claudeRelaunchMatches(session) },
                authorize: { try authorize() },
            )
        }
    }

    /// Runs uncancelled so a cancelled watch task or active reserve on `/goal clear` never leaves a dead tile.
    private func recoverClaudeAfterFailedGoalRelaunch(
        _ session: WorkspaceSession, isClear: Bool, permit: CockpitGlobalStopPermit,
    ) async {
        await Task { @MainActor in
            guard CockpitRuntimeSwitchTransactions.permitsRestore(session.id) else { return }
            let authorize: @MainActor @Sendable () throws -> Void = {
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                try CockpitScopeStopLatch.shared.requireAllowed(session: session.id, project: session.projectID)
                if !isClear {
                    try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
                }
                guard claudeRelaunchMatches(session) else { throw SessionInputNotWanted() }
            }
            do {
                try authorize()
                _ = try await restoreClaudeSessionResult(
                    session, focusAfterRestore: false, permitsFreshStart: false, authorizeLaunch: authorize,
                )
            } catch {
                CockpitOrchestrationLog.logger.notice("Claude goal relaunch recovery unconfirmed; no fresh start")
            }
        }.value
    }

    /// Refreshes a stored wait's timestamp after a Cockpit clear-relaunch so `CockpitRestartGoalWaits` does not
    /// mistake that clear-relaunch for an awaited external restart.
    func refreshGoalWaitAfterClearRelaunch(_ wait: ClaudeGoalWait, session: WorkspaceSession) {
        guard CockpitClaudeGoalWaits.wait(for: session.id) == wait else { return }
        let processStart = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier
            .flatMap { CockpitProcessAncestryStarts.startDate(of: $0) }
        CockpitClaudeGoalWaits.set(wait.relaunched(since: max(Date(), processStart ?? Date())), for: session.id)
    }

    /// Sends a goal-resume message over the Claude peer socket while re-checking `stillWanted` on every retry.
    func relayGoalResumeMessage(
        to session: WorkspaceSession, deadline: Date, stillWanted: @escaping @MainActor () -> Bool,
    ) async throws -> SessionRelayOutcome {
        while !Task.isCancelled {
            guard stillWanted() else { throw SessionInputNotWanted() }
            let outcome = await relayOverOwnChannel(CockpitClaudeGoals.resumeMessage, sender: .cockpit, to: session)
            guard outcome == .notYet else { return outcome }
            guard Date() < deadline else { return .unavailable }
            try await Task.sleep(for: CockpitSessionInputs.retryInterval)
        }
        throw CancellationError()
    }
}
