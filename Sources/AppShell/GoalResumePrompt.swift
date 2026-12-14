import CodexAPI
import CoreDomain
import Foundation
import TerminalAPI

/// Recognizes the native Codex TUI question shown when a thread with a paused goal is resumed.
/// Only the exact state "question visible, option 1 (Resume goal) selected" qualifies, so a
/// confirming Return can never pick "Leave paused" or reach an ordinary composer.
enum GoalResumePrompt {
    /// Measured on codex-cli 0.174.0 (TC#268 P7, 06.12.2026): `codex resume` offers no flag or RPC to
    /// answer the TUI startup picker "Resume paused goal?"; one Return remains a marked fallback.
    static let fallbackReason = "Codex-TUI-Startdialog bietet keinen Protokoll- oder CLI-Schalter"

    static func isAwaitingResumeConfirmation(_ text: String) -> Bool {
        let lines = text.replacingOccurrences(of: "\u{0}", with: " ")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.suffix(60)
        guard let question = lines.lastIndex(of: "Resume paused goal?") else { return false }
        let tail = lines[question...].joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let selected = "› 1. Resume goal Mark it active and continue when idle "
        let footer = " enter select · esc back"
        return ["/goal", "/goal resume later"].contains { command in
            tail.hasSuffix(selected + "2. Leave paused Keep it paused; use " + command + footer)
        }
    }

    static func confirmsBlockedGoalResume(
        before: CodexThreadGoalSnapshot, after: CodexThreadGoalSnapshot, promptStillVisible: Bool,
    ) -> Bool {
        before.state == .blocked && after.state == .active && !promptStillVisible
            && before.createdAt == after.createdAt && before.objective == after.objective
            && before.tokenBudget == after.tokenBudget
    }
}

/// Exact native goal evidence captured from a live native read before recovery.
struct GoalResumeAuthorization: Codable, Equatable {
    let accountID: AccountID
    let historyAccountID: AccountID
    let threadID: String
    let workingDirectory: String?
    let createdAt: Int64
    let objective: String
    let tokenBudget: Int64?
    let observedState: CodexThreadGoalState?

    init?(observation: CockpitNativeGoalObservation.Observation, allowBlocked: Bool = false) {
        guard let goal = observation.goal,
              goal.state == .active || (allowBlocked && goal.state == .blocked),
              let createdAt = goal.createdAt else { return nil }
        accountID = observation.reference.accountID
        historyAccountID = observation.reference.historyAccountID
        threadID = observation.reference.threadID
        workingDirectory = observation.reference.workingDirectory
        self.createdAt = createdAt; objective = goal.objective; tokenBudget = goal.tokenBudget
        observedState = goal.state
    }

    func matches(_ session: WorkspaceSession, goal: CodexThreadGoalSnapshot) -> Bool {
        accountID == session.accountID && historyAccountID == session.effectiveHistoryAccountID
            && threadID == session.threadID && (workingDirectory.map { $0 == session.path } ?? true)
            && createdAt == goal.createdAt
            && objective == goal.objective && tokenBudget == goal.tokenBudget
            && (goal.state != .blocked || (observedState == .blocked && workingDirectory != nil))
            && (observedState != .blocked || goal.state == .blocked)
    }

    static func permits(
        _ goal: CodexThreadGoalSnapshot, session: WorkspaceSession, restart: Self?,
        manualPause: Bool, userInputGeneration: UInt64, explicitlyResumesGoal: Bool = false,
        hasNewInput: Bool = false,
    ) -> Bool {
        guard !manualPause, goal.createdAt != nil else { return false }
        if goal.state == .active || (explicitlyResumesGoal && [.blocked, .paused].contains(goal.state)) {
            return true
        }
        // An agent-blocked Goal is resumed automatically only for new input (BlockedGoalHold).
        return (goal.state == .paused || (goal.state == .blocked && hasNewInput)) && userInputGeneration == 0
            && restart?.matches(session, goal: goal) == true
    }
}

/// The TUI asks once at process startup. Persist the attempted answer before sending, so an
/// uncertain write or Cockpit restart cannot replay Return into the same process's composer.
@MainActor
enum GoalResumeConfirmation {
    static let key = "cockpit.native-goal.resume-confirmation-attempts"

    struct Target: Codable, Equatable {
        let accountID: AccountID
        let threadID: String
        let processIdentifier: Int32
        let seconds: UInt64
        let microseconds: UInt64

        init(accountID: AccountID, threadID: String, process: TerminalProcessIdentity) {
            self.accountID = accountID; self.threadID = threadID
            processIdentifier = process.processIdentifier
            seconds = process.seconds; microseconds = process.microseconds
        }
    }

    static func claim(_ target: Target, sessionID: SessionID, defaults: UserDefaults = .cockpit) -> Bool {
        let stored: [String: Target]
        if let data = defaults.data(forKey: key) {
            guard let decoded = try? JSONDecoder().decode([String: Target].self, from: data) else { return false }
            stored = decoded
        } else {
            guard defaults.object(forKey: key) == nil else { return false }
            stored = [:]
        }
        let id = sessionID.rawValue.uuidString
        guard stored[id] != target else { return false }
        var next = stored
        next[id] = target
        guard let data = try? JSONEncoder().encode(next) else { return false }
        defaults.set(data, forKey: key)
        return defaults.synchronize() && defaults.data(forKey: key) == data
    }
}

extension SessionTilePresentationStatus {
    static func goalResumeStatus(snapshot: String) -> Self? {
        guard GoalResumePrompt.isAwaitingResumeConfirmation(snapshot) else { return nil }
        return Self(
            title: String(localized: "Goal pausiert", bundle: .main),
            systemImage: "pause.circle.fill",
            color: .orange,
            action: .resumeGoal,
            detail: String(
                localized: "Codex fragt im Terminal, ob das pausierte native Goal fortgesetzt werden soll.",
                bundle: .main,
            ),
        )
    }
}

extension WorkspaceSessionRuntime {
    /// Confirms the preselected "Resume goal" option, re-checking the prompt right before sending.
    @discardableResult
    func confirmGoalResumePrompt(
        defaults: UserDefaults = .cockpit, beforeSend: (@MainActor () -> Void)? = nil,
    ) -> Bool {
        attention.sample()
        guard lifecycle.isRunning, lifecycle.showsLiveScreen,
              !CockpitScopeStopLatch.shared.blocks(session: sessionID),
              (try? CockpitAccountWorkReserve.shared.requireWork(accountID)) != nil,
              let threadID, !threadID.isEmpty, let process = lifecycle.existingProcessIdentity,
              GoalResumePrompt.isAwaitingResumeConfirmation(lifecycle.liveScreenText),
              GoalResumeConfirmation.claim(
                  .init(accountID: accountID, threadID: threadID, process: process),
                  sessionID: sessionID, defaults: defaults,
              ) else {
            return false
        }
        beforeSend?()
        let id = sessionID.rawValue
        let note = ClaudeGoalChannel.fallbackNote(GoalResumePrompt.fallbackReason)
        CockpitOrchestrationLog.logger.notice(
            "codex goal resume prompt (\(id, privacy: .public)): \(note, privacy: .public)",
        )
        return (try? lifecycle.send(Data("\r".utf8))) != nil
    }
}

/// What the Cockpit enters into a session's input line for the coordinator or the user.
enum SessionInputKind: String {
    case goal
    case message

    func failureNote(label: String, reason: String) -> String {
        self == .goal ? String(localized: "Ziel für \(label) nicht angekommen: \(reason)", bundle: .main)
            : String(localized: "Nachricht für \(label) nicht angekommen: \(reason)", bundle: .main)
    }
}

/// What became of a goal: start argument, protocol, typed (or marked fallback), or held by the tile.
enum SessionGoalDelivery {
    case startArgument
    case protocolChannel
    case typed
    case typedFallback(reason: String)
    case heldByTile(Error)

    var fallbackReason: String? {
        if case let .typedFallback(reason) = self {
            return reason
        }
        return nil
    }
}

/// Result of attempting Codex/DeepSeek session-input delivery over the app-server (TC#268 P7 + P6).
enum CodexSessionInputResult: Equatable {
    case accepted(turnID: String)
    case fallback(reason: String)
}

extension CockpitRootView {
    /// Delivers a Codex/DeepSeek message from `deliverSessionInput` over the app-server (P6).
    func deliverCodexSessionMessage(
        _ text: String, to session: WorkspaceSession, permit: CockpitGlobalStopPermit,
    ) async throws -> CodexSessionInputResult {
        let actionID = UUID()
        let binding = RuntimeSwitchSourceBinding(session)
        let until = Date().addingTimeInterval(CockpitSessionInputs.deadline)
        let stillCurrent: @MainActor () -> Bool = {
            CockpitGlobalStopPolicy.shared.isCurrent(permit) && !scopeStopped(session)
                && workspaceSessions.contains {
                    RuntimeSwitchSourceBinding($0) == binding && $0.permissions == session.permissions
                }
        }
        while true {
            guard stillCurrent() else { throw SessionInputNotWanted() }
            let outcome = await deliverCodexTextOverAppServer(
                text, actionID: actionID, to: session, asUser: false, stillWanted: stillCurrent,
            )
            switch outcome {
            case let .accepted(turnID): return .accepted(turnID: turnID)
            case let .fallback(reason): return .fallback(reason: reason)
            case let .unconfirmed(reason): throw NativeControlError(reason)
            case let .deferred(reason):
                guard Date() < until else { throw NativeControlError(reason) }
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    func completeCodexSessionGoal(_ session: WorkspaceSession, expectedObjective: String?) async throws {
        guard let commands = sessionCommands, let thread = session.threadID else {
            throw NativeControlError(String(localized: "Zielzustand nicht bestätigt", bundle: .main))
        }
        if let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread),
           goal.state != .complete {
            try Self.requireObjective(expectedObjective, current: goal.objective)
            try await commands.completeThreadGoal(accountID: session.accountID, threadID: thread)
        }
    }

    func recordSessionInputOutcome(
        _ kind: SessionInputKind, text: String, label: String, session: WorkspaceSession, fallback: String,
    ) async {
        let suffix = fallback.isEmpty ? "" : " (\(ClaudeGoalChannel.fallbackNote(fallback)))"
        switch kind {
        case .goal:
            let confirmed = await confirmGoal(text, in: session)
            let base = confirmed
                ? String(localized: "Ziel in \(label) bestätigt.", bundle: .main)
                : String(localized: "Ziel in \(label) eingegeben, aber noch nicht als aktiv bestätigt.", bundle: .main)
            await noteSessionInput(base + suffix, session: session, failed: !confirmed, reached: confirmed)
        case .message:
            let note = String(localized: "Nachricht an \(label) eingegeben.", bundle: .main) + suffix
            await noteSessionInput(note, session: session, reached: true)
        }
    }

    func noteSessionInput(
        _ text: String, session: WorkspaceSession, failed: Bool = false, reached: Bool = false,
    ) async {
        await orchestration?.noteSessionEvent(
            text, sessionID: session.id, sessionTitle: "\(session.project) · \(session.session)",
            failed: failed, reached: reached,
        )
    }
}
