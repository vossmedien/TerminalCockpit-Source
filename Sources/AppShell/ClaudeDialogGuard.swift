import ClaudeCLIAdapter
import CoreDomain
import Foundation
import ProjectFeature
import SessionFeature
import TerminalAPI

/// A selection Claude draws in its terminal (its question dialog, a permission prompt) takes any
/// Return as picking the highlighted option. Automatic input therefore waits while one is open;
/// on 28.09. a `/goal` typed after a restart answered a question with its recommended option.
@MainActor
enum ClaudeDialogGuard {
    static func isOpen(_ sessionID: SessionID, screen: String) -> Bool {
        ClaudeActivityMonitor.shared.attention[sessionID]?.dialog != nil
            || isOpen(screen: screen)
            || openCodeWaitsForPerson(screen)
    }

    /// OpenCode's `question` form and its permission prompt take a Return the same way, but they
    /// draw a `┃` frame without the `❯`/`›` cursor, so neither `TerminalChoiceParser` nor
    /// `TerminalChoicePage` sees them (17.11.2026: a Return answered a `question` with „ja“).
    static func openCodeWaitsForPerson(_ screen: String) -> Bool {
        ScreenStateRules.openCodeWaitsForPerson(screen, rules: ScreenStateRuleStore.shared.rules)
    }

    /// The screen shows the list at once; the transcript only after the next read (Claude 2.1.284
    /// writes the question there only once it is answered). A dialog whose list is out of view
    /// still holds automatic input and Escape back.
    nonisolated static func isOpen(screen: String) -> Bool {
        !TerminalChoiceParser.choices(in: screen).isEmpty || TerminalChoicePage.showsDialogFrame(in: screen)
    }
}

/// Claude's TUI has one input line, shared with the user. Automatic input waits while the user
/// types in the tile or left a draft there, so it neither lands in their text nor sends it.
enum ClaudeUserInput {
    static let quiet: TimeInterval = 20

    static func typedRecently(_ lastKey: Date?, now: Date = Date()) -> Bool {
        lastKey.map { now.timeIntervalSince($0) < quiet } ?? false
    }

    /// `own` is the text the Cockpit itself is typing or left pending; it is no user draft.
    static func isBusy(lastKey: Date?, screen: String, own: String?, now: Date = Date()) -> Bool {
        if typedRecently(lastKey, now: now) {
            return true
        }
        guard ClaudeInputBox.draft(in: screen) != nil else { return false }
        return own.map { !ClaudeInputBox.contains($0, in: screen) } ?? true
    }
}

struct ClaudeUserTypingError: LocalizedError {
    var errorDescription: String? {
        String(
            localized: "Du tippst gerade in der Session; die Nachricht wartet, bis die Eingabe frei ist.",
            bundle: .main,
        )
    }
}

struct ClaudeDialogOpenError: LocalizedError {
    var errorDescription: String? {
        String(
            localized: "In der Session ist eine Auswahlfrage offen; die Eingabe wartet, bis sie beantwortet ist.",
            bundle: .main,
        )
    }
}

extension CockpitRootView {
    func claudeDialogIsOpen(_ sessionID: SessionID) -> Bool {
        let screen = runtimeStore.runtime(for: sessionID)?.lifecycle.liveScreenText ?? ""
        return ClaudeDialogGuard.isOpen(sessionID, screen: screen)
    }
}

extension CockpitRootView {
    /// Tiles whose current Claude process has drawn its input, keyed by tile, with their conversation.
    /// A process start comes from the per-PID cache the Claude pass keeps (TC#81 E5e: the kernel was asked
    /// for every Claude tile twice per pass, once for the delivery and once for the goals).
    func readyClaudeConversations() async -> [UUID: UUID] {
        var starts: [UUID: Date] = [:]
        var apiStarts: [UUID: (UUID, Int32, Date)] = [:]
        for session in workspaceSessions where session.isClaudeSession {
            if let pid = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier,
               let start = CockpitProcessAncestryStarts.startDate(of: pid) {
                if ClaudeAccountsController.shared.isAPI(session.accountID),
                   let conversation = session.threadID.flatMap(UUID.init(uuidString:)) {
                    apiStarts[session.id.rawValue] = (conversation, pid, start)
                } else {
                    starts[session.id.rawValue] = start
                }
            }
        }
        return await Task.detached(priority: .utility) {
            var ready = ClaudeUsageBridge.currentSessionIDs(drawnAfter: starts)
            for (tile, (conversation, process, start)) in apiStarts
                where ClaudeUsageBridge.apiConsoleIsReady(
                    tile: tile,
                    conversation: conversation,
                    process: process,
                    startedAt: start,
                ) {
                ready[tile] = conversation
            }
            return ready
        }.value
    }

    /// One typing slot per tile: a message still being confirmed in one tile (up to minutes)
    /// holds up neither the other tiles nor the rest of the delivery pass.
    static func claudeTypingSlot(_ sessionID: SessionID) -> String {
        "claude-type-\(sessionID.rawValue.uuidString)"
    }

    func claudeTypingIsBusy(_ sessionID: SessionID) -> Bool {
        CockpitQuestionLoop.inFlight.contains(Self.claudeTypingSlot(sessionID)) || CockpitTypingLock.isHeld(sessionID)
    }

    func typeIntoClaudeInOwnSlot(_ text: String, sessionID: SessionID) {
        let store = runtimeStore
        CockpitQuestionLoop.runDetached(Self.claudeTypingSlot(sessionID)) {
            try? await Self.typeIntoClaude(text, sessionID: sessionID, store: store)
        }
    }
}

extension CockpitRootView {
    /// Automatic input may go in now: no selection open, no typing of the Cockpit's own in
    /// progress and the user not typing. Checked before counting an attempt, so nothing is lost.
    func claudeMayType(_ sessionID: SessionID) -> Bool {
        !claudeDialogIsOpen(sessionID) && !claudeTypingIsBusy(sessionID) && !claudeUserIsTyping(sessionID)
    }

    /// Checked before a delivery counts an attempt, so a message only waits and is never lost.
    func claudeUserIsTyping(_ sessionID: SessionID) -> Bool {
        guard let lifecycle = runtimeStore.runtime(for: sessionID)?.lifecycle else { return false }
        return ClaudeUserInput.isBusy(
            lastKey: lifecycle.lastUserKeystroke, screen: lifecycle.liveInputScreenText,
            own: ClaudeUnsentMessages.pending[sessionID],
        )
    }
}

extension CockpitUnfulfillableGoals {
    enum GoalClearRelaunchOutcome: Equatable {
        case cleared
        case blocked
        case fallback(String)
    }

    static let goalClearArguments = ["--", "/goal clear"]

    /// Appends `-- /goal clear` to a local `--resume` launch configuration. Measured on Claude Code
    /// 2.1.337 (06.12.2026): the start argument runs as a local command ("Goal cleared: …"), no model turn.
    static func goalClearLaunchConfiguration(
        from configuration: TerminalLaunchConfiguration,
    ) -> TerminalLaunchConfiguration? {
        guard configuration.persistence?.remote == nil, configuration.arguments.contains("--resume"),
              !configuration.arguments.contains("--") else { return nil }
        let updated = configuration.withArguments(configuration.arguments + goalClearArguments)
        return (try? updated.validate()) != nil ? updated : nil
    }

    /// The tile's remembered start plan without the one-time clear: a later restart from "…" reuses it
    /// and must not clear a goal set since.
    static func withoutGoalClear(_ configuration: TerminalLaunchConfiguration) -> TerminalLaunchConfiguration {
        guard configuration.arguments.suffix(goalClearArguments.count).elementsEqual(goalClearArguments)
        else { return configuration }
        return configuration.withArguments(Array(configuration.arguments.dropLast(goalClearArguments.count)))
    }
}

private extension TerminalLaunchConfiguration {
    func withArguments(_ arguments: [String]) -> TerminalLaunchConfiguration {
        TerminalLaunchConfiguration(
            executable: executable, arguments: arguments, workingDirectory: workingDirectory,
            environment: environment, inheritsEnvironment: inheritsEnvironment, scrollbackLines: scrollbackLines,
        ).persisting(persistence)
    }
}

extension CockpitRootView {
    /// True when cleared via relaunch, false when stopped/reserved, nil after recording a fallback notice.
    func clearGoalViaRelaunchOrNotice(_ id: SessionID) async -> Bool? {
        switch await clearGoalViaRelaunch(id) {
        case .cleared:
            WatchdogSlashFallback.clearFeedback(kind: .goalClear, sessionID: id)
            return true
        case .blocked: return false
        case let .fallback(reason):
            let dedup = "goal-clear|\(id.rawValue.uuidString)|\(reason)"
            if let entry = WatchdogSlashFallback.record(
                kind: .goalClear, sessionID: id, typedFallback: true, reason: reason, dedupKey: dedup,
            ) {
                CockpitAccountWorkReserve.shared.inputFeedback[id] = entry.noticeText
            }
            return nil
        }
    }

    private func prepareGoalClearLaunch(
        _ session: WorkspaceSession, conversation: UUID,
    ) async -> Result<TerminalLaunchConfiguration, NativeControlError> {
        let state = await ClaudeResumeState.read(
            sessionID: conversation, directory: URL(fileURLWithPath: session.path),
            configurationDirectory: ClaudeAccountsController.shared.configurationDirectory(for: session.accountID),
        )
        guard state.canResume else { return .failure(.init("Keine wiederaufnehmbare Claude-Konversation vorhanden")) }
        // A relaunch ends a running turn, background shells and subagents; typing the clear leaves them.
        guard !state.wasWorking else {
            return .failure(.init("Zug, Hintergrundaufgabe oder Subagent läuft noch; ein Relaunch würde sie beenden"))
        }
        do {
            let base = try await restoredClaudeConfiguration(session, sessionID: conversation, canResume: true)
            guard let config = CockpitUnfulfillableGoals.goalClearLaunchConfiguration(from: base) else {
                return .failure(.init("Startkonfiguration (z. B. Remote-Kachel) nimmt kein Startargument an"))
            }
            return .success(config)
        } catch {
            return .failure(.init("Startkonfiguration für Relaunch fehlgeschlagen (\(error.localizedDescription))"))
        }
    }

    private func clearGoalViaRelaunch(_ id: SessionID) async -> CockpitUnfulfillableGoals.GoalClearRelaunchOutcome {
        guard let session = workspaceSessions.first(where: { $0.id == id && $0.isClaudeSession }),
              let runtime = runtimeStore.runtime(for: id), runtime.lifecycle.isRunning,
              let conversation = session.threadID.flatMap(UUID.init(uuidString:))
        else { return .fallback("Kachel oder Konversation für Relaunch nicht bereit") }
        guard !ClaudeAccountsController.shared.isAPI(session.accountID) else {
            return .fallback("Claude-API-Kachel unterstützt keinen Relaunch mit Startargument")
        }
        let permit: CockpitGlobalStopPermit
        do {
            permit = try scopeWorkPermit(session.id, session.projectID)
            try requireClaudeRelaunch(session, permit: permit)
        } catch { return .blocked }
        let clearConfig: TerminalLaunchConfiguration
        switch await prepareGoalClearLaunch(session, conversation: conversation) {
        case let .success(config): clearConfig = config
        case let .failure(error): return .fallback(error.localizedDescription)
        }
        // Whatever the start's outcome, the remembered plan never keeps the one-time clear.
        defer {
            runtime.lastResourceConfiguration = runtime.lastResourceConfiguration
                .map(CockpitUnfulfillableGoals.withoutGoalClear)
        }
        return await relaunchForGoalClear(session, runtime: runtime, configuration: clearConfig, permit: permit)
    }

    private func relaunchForGoalClear(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        configuration clearConfig: TerminalLaunchConfiguration, permit: CockpitGlobalStopPermit,
    ) async -> CockpitUnfulfillableGoals.GoalClearRelaunchOutcome {
        do {
            try requireClaudeRelaunch(session, permit: permit)
            try await runtime.lifecycle.stop()
            ClaudeUsageBridge.clearStatusLine(forTile: session.id.rawValue)
            try await startRestoredClaudeRuntime(
                session.restoredClaudeSession(), runtime: runtime, configuration: clearConfig,
                stillWanted: { _ in claudeRelaunchMatches(session) },
                authorize: { try requireClaudeRelaunch(session, permit: permit) },
            )
            let uid = session.id.rawValue.uuidString
            CockpitOrchestrationLog.logger.notice("goal cleared via relaunch (no slash): \(uid, privacy: .public)")
            return .cleared
        } catch {
            await recoverOriginalClaudeAfterSwitch(session, permit: permit)
            guard WatchdogSlashFallback.allowsTypedFallback(
                error: error, permitCurrent: CockpitGlobalStopPolicy.shared.isCurrent(permit),
                scopeStopped: scopeStopped(session),
                reserveBlocked: CockpitAccountWorkReserve.shared.blocked[session.accountID] != nil,
            ) else { return .blocked }
            return .fallback("Relaunch für /goal clear fehlgeschlagen (\(error.localizedDescription))")
        }
    }
}
