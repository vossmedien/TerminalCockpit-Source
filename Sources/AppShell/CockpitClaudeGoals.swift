import ClaudeCLIAdapter
import CoreDomain
import Foundation
import SessionFeature

/// The objective a Claude tile pursues, taken over from the Codex goal it replaced. Claude Code
/// keeps working toward a goal set with its own `/goal` command until a check after each turn
/// finds it met. Every process the Cockpit starts with an open goal carries the command as its start
/// argument (`ClaudeStartGoal`, #284); only a running process without it gets the command typed, as a
/// marked fallback at a quiet tile (`ClaudeGoalFallback`).
@MainActor
enum CockpitClaudeGoals {
    static let key = "cockpit.claude.goals"
    /// How long the tile must be quiet before the resume message goes in.
    static let idleBeforeCommand: TimeInterval = 20
    /// How long Claude may take to answer `/goal` with "Goal set" before it is typed once more.
    static let confirmation: TimeInterval = 120
    static let maximumCommandAttempts = 2
    /// Conversations whose current Claude process already received `/goal`.
    static var commandSent = Set<UUID>()
    /// When `/goal` was last typed into a conversation, how often, and into which process.
    static var commandAttempts: [UUID: ClaudeGoalAttempt] = [:]
    /// Why a goal was held back, logged once per conversation and reason.
    static var lastHold: [UUID: String] = [:]
    /// Conversations whose goal, typed by the Cockpit, was seen set: only such a goal can have ended.
    static var confirmedGoal = Set<UUID>()

    /// One entry looked up in the stored dictionary: bridging all of it to `[String: String]` on every
    /// call made each pass over the tiles O(sessions × stored goals) (1718 sample: 153 goals, the casts
    /// ~78 of the question loop's 305 main-thread samples).
    static func goal(for sessionID: SessionID, defaults: UserDefaults = .cockpit) -> String? {
        (defaults.object(forKey: key) as? NSDictionary)?[sessionID.rawValue.uuidString] as? String
    }

    /// A lead's role ("Projekt-Lead · … Dauerhafte Projektkoordination") never becomes a goal, whoever
    /// hands it over: it is never met and loops (`ProjectLeadGoal`). Leads and the orchestrator get no
    /// stored goal at all (`CockpitGoalFreeRoles`); clearing one stays possible.
    static func set(_ goal: String?, for sessionID: SessionID, defaults: UserDefaults = .cockpit) {
        var stored = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        let trimmed = goal.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let trimmed, ProjectLeadGoal.isRoleGoal(trimmed) || CockpitGoalFreeRoles.refuses(sessionID) {
            return
        }
        stored[sessionID.rawValue.uuidString] = trimmed?.isEmpty == false ? trimmed : nil
        defaults.set(stored, forKey: key)
    }

    /// A new goal is typed afresh, whatever an earlier one of the conversation went through.
    static func forgetCommand(for conversation: UUID) {
        commandSent.remove(conversation)
        confirmedGoal.remove(conversation)
        commandAttempts[conversation] = nil
        lastHold[conversation] = nil
        ClaudeStartGoal.shownInHead.remove(conversation)
    }

    static func noteTyped(_ conversation: UUID, process: Int32?, now: Date = Date()) {
        commandSent.insert(conversation)
        confirmedGoal.remove(conversation)
        let count = attempt(for: conversation, process: process).map { $0.count + 1 } ?? 1
        commandAttempts[conversation] = .init(count: count, at: now, process: process)
    }

    /// The attempts into the conversation's current process; a restarted process starts afresh.
    static func attempt(for conversation: UUID, process: Int32?) -> ClaudeGoalAttempt? {
        commandAttempts[conversation].flatMap { $0.process == process ? $0 : nil }
    }

    /// Longer pastes turn into a "[Pasted text]" placeholder that Claude no longer reads as a
    /// command; around 780 characters still pass, so the condition stays below that.
    static let maximumConditionLength = 700

    static let resumeMessage = "Bitte mach am Ziel weiter; die Verbindung ist wieder da."
    static var lastResume: [UUID: Date] = [:]

    /// At most one resume message every five minutes, so an outage does not fill the chat.
    static func admitResume(for conversation: UUID, now: Date = Date()) -> Bool {
        guard now.timeIntervalSince(lastResume[conversation] ?? .distantPast) > 300 else { return false }
        lastResume[conversation] = now
        return true
    }

    /// `/goal` takes its condition on one line, without control characters; a long goal is cut at a sentence
    /// end and names only its own handover: the repository's goal prompt was demanded also for Git upkeep (TC#350).
    static func command(for goal: String) -> String {
        let line = goal
            .split { $0.isNewline || $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
            .joined(separator: " ")
        guard line.count > maximumConditionLength else { return "/goal " + line }
        let note = " (vollständiges Ziel siehe Auftrag, mit dem dieses Ziel gesetzt wurde)"
        let limited = String(line.prefix(maximumConditionLength - note.count))
        let sentence = limited.range(of: ". ", options: .backwards).map { String(limited[..<$0.lowerBound]) + "." }
        return "/goal " + (sentence ?? limited) + note
    }
}

struct ClaudeGoalAttempt: Equatable {
    var count: Int
    var at: Date
    var process: Int32?
}

/// What the goal driver does for one tile in one round.
enum ClaudeGoalStep: Equatable {
    /// Type `/goal` now.
    case command
    /// Ask Claude to go on with a goal it paused after connection failures.
    case resume
    /// Nothing now; the reason goes to the log once.
    case hold(String)
    /// Claude showed this goal as set; nothing more to do.
    case confirmed
}

/// Where the tile stands, read before each round.
struct ClaudeGoalSituation {
    var goal: String
    var transcript: ClaudeTranscript?
    /// `/goal` was typed into the current process in this run; how often and when last.
    var attempt: ClaudeGoalAttempt?
    /// Claude works on a turn right now.
    var working: Bool
    /// The last transcript activity, for the resume message only.
    var lastActivity: Date?
    /// The process's start goal shows set at the transcript's head, beyond its tail (TC#294).
    var startGoalShown = false
}

extension CockpitClaudeGoals {
    /// A process started with its goal counts as attempted (`adoptStartArgument`) and is never typed into.
    /// Any other running process has no way to the goal but typing (ADR 0027): that marked fallback waits
    /// for a quiet tile and never goes in during a turn (lead decision #284, 6.12.2026). A "Goal set" from
    /// before this run proves nothing: a resumed process may not carry the goal.
    static func step(_ situation: ClaudeGoalSituation, now: Date = Date()) -> ClaudeGoalStep {
        guard let attempt = situation.attempt else {
            return situation.working ? .hold("fallback waits for a quiet tile") : .command
        }
        if let transcript = situation.transcript {
            // A goal paused by a usage limit resumes by itself at the reset; asking earlier only drew the
            // limit reply again (7DC63B, 16.11.2026: 21 resume messages in 100 minutes).
            if transcript.isGoalPaused, !transcript.isGoalCheckCapped, !transcript.isUsageLimited(at: now),
               isQuiet(situation, now: now) {
                return .resume
            }
            if transcript.isGoalPaused || isShowing(situation.goal, in: transcript) {
                return .confirmed
            }
            if let achieved = transcript.achievedGoal, isShowing(situation.goal, condition: achieved) {
                return .confirmed
            }
            if transcript.hasActiveGoal, transcript.goalCondition == nil,
               transcript.goalSetAt.map({ $0 >= attempt.at }) ?? true {
                return .confirmed
            }
        }
        if situation.startGoalShown {
            return .confirmed
        }
        guard now.timeIntervalSince(attempt.at) >= confirmation else { return .hold("awaiting Goal set") }
        // Typed during a turn, "Goal set" stays a queued note until the turn ends (2.1.x, 1.11.2026):
        // the transcript shows no goal yet, and the same command would only reach the tile again.
        let recentWork = situation.transcript?.lastWorkAt.map {
            $0 >= attempt.at && now.timeIntervalSince($0) < ClaudeTranscript.goalCheckWindow
        } ?? false
        let runningTool = situation.transcript?.pendingToolUseAt.map {
            now.timeIntervalSince($0) < ClaudeTranscript.toolCallLimit
        } ?? false
        guard !situation.working, !recentWork, !runningTool else { return .hold("awaiting the turn's end") }
        guard attempt.count < maximumCommandAttempts else { return .hold("Goal set never shown") }
        return .command
    }

    /// The transcript shows this goal set and not yet met, as `command(for:)` worded it.
    static func isShowing(_ goal: String, in transcript: ClaudeTranscript) -> Bool {
        guard transcript.hasActiveGoal, let shown = transcript.goalCondition else { return false }
        return isShowing(goal, condition: shown)
    }

    static func isShowing(_ goal: String, condition shown: String) -> Bool {
        CockpitSessionInputs.sameGoal(shown, String(command(for: goal).dropFirst("/goal ".count)))
    }

    /// A step that types (`/goal`, the resume message) goes in only while `mayType` holds, asked now; the
    /// others type nothing and read no screen.
    static func admits(_ step: ClaudeGoalStep, mayType: () -> Bool) -> Bool {
        switch step {
        case .command, .resume: mayType()
        case .hold, .confirmed: true
        }
    }

    private static func isQuiet(_ situation: ClaudeGoalSituation, now: Date) -> Bool {
        !situation.working && now.timeIntervalSince(situation.lastActivity ?? .distantPast) >= idleBeforeCommand
    }
}

extension CockpitRootView {
    /// Confirms the tile's goal in Claude: a process started with it as argument is only read; a running
    /// process without it gets the command typed as the marked fallback once the tile is quiet, and once
    /// more without "Goal set". Claude is asked over its channel to go on when it paused its goal after
    /// connection failures.
    /// The screen guards (dialog, user typing) are read only for a round that types, after the transcript
    /// read (TC#81 E5e): every pass read them for each tile with a goal (1909: 40 of the slot's 60 samples).
    func driveClaudeGoals() async {
        let ready = await readyClaudeConversations()
        refreshGoalFreeRoles()
        for session in workspaceSessions
            where session.isClaudeSession && !CockpitClaudeMigration.inFlight.contains(session.id)
            && !CockpitRuntimeSwitchTransactions.held.contains(session.id) {
            if CockpitGoalFreeRoles.refuses(session.id), CockpitClaudeGoals.goal(for: session.id) != nil {
                // Stored before the rule or by an earlier role change: never typed again.
                CockpitClaudeGoals.set(nil, for: session.id)
                continue
            }
            guard let goal = CockpitClaudeGoals.goal(for: session.id),
                  CockpitClaudeGoalWaits.wait(for: session.id) == nil,
                  let conversation = session.threadID.flatMap(UUID.init(uuidString:)),
                  CockpitClaudeFirstMessages.all()[session.id.rawValue.uuidString] == nil,
                  ready[session.id.rawValue] == conversation,
                  let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning,
                  !CockpitSessionInputs.isDeliveringGoal(session.id), !claudeTypingIsBusy(session.id)
            else { continue }
            let directory = URL(fileURLWithPath: session.path)
            let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
            let transcript = await Task.detached(priority: .utility) {
                ClaudeTranscript.read(
                    sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                    tailBytes: 300_000,
                )
            }.value
            if let transcript, CockpitClaudeGoals.isFinished(goal, transcript: transcript, conversation: conversation) {
                CockpitClaudeGoals.set(nil, for: session.id)
                CockpitOrchestrationLog.logger.notice("goal met in \(session.project, privacy: .public)")
                continue
            }
            CockpitClaudeGoals.adoptStartArgument(conversation, process: lifecycle.processIdentifier, goal: goal)
            let situation = await goalSituation(goal, session: session, lifecycle: lifecycle, transcript: transcript)
            await noteUnsetStartGoal(situation, session: session, conversation: conversation)
            guard let text = goalInput(situation, session: session, lifecycle: lifecycle) else { continue }
            await noteTypedGoalFallback(session, conversation: conversation)
            typeIntoClaudeInOwnSlot(text, sessionID: session.id)
        }
    }

    /// What the round types into the tile, if anything.
    private func goalInput(
        _ situation: ClaudeGoalSituation, session: WorkspaceSession, lifecycle: TerminalLifecycleController,
    ) -> String? {
        guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)) else { return nil }
        let step = CockpitClaudeGoals.step(situation)
        // A dialog or a draft may have appeared during the read; Return would pick its option.
        guard CockpitClaudeGoals.admits(step, mayType: { claudeMayType(session.id) }) else { return nil }
        switch step {
        case .command:
            CockpitClaudeGoals.noteTyped(conversation, process: lifecycle.processIdentifier)
            let attempt = CockpitClaudeGoals.commandAttempts[conversation]?.count ?? 1
            let receipt = "goal typed (fallback) \(attempt) in \(session.project): \(ClaudeGoalFallback.reason)"
            CockpitOrchestrationLog.logger.notice("\(receipt, privacy: .public)")
            return CockpitClaudeGoals.command(for: situation.goal)
        case .resume:
            guard CockpitClaudeGoals.admitResume(for: conversation) else { return nil }
            // Claude pauses its goal after repeated API failures and waits for a message: the Cockpit's
            // own, over the tile's channel (typed only where that is missing; ADR 0027).
            sendToClaudeWhenReady(CockpitClaudeGoals.resumeMessage, sessionID: session.id)
            return nil
        case let .hold(reason):
            CockpitClaudeGoals.logOnce(reason, conversation: conversation, project: session.project)
            return nil
        case .confirmed:
            CockpitClaudeGoals.confirmedGoal.insert(conversation)
            CockpitClaudeGoals.logOnce("confirmed", conversation: conversation, project: session.project)
            return nil
        }
    }
}

extension CockpitClaudeGoals {
    /// Each hold reason once per conversation, so the log says why a goal is missing.
    static func logOnce(_ reason: String, conversation: UUID, project: String) {
        guard lastHold[conversation] != reason else { return }
        lastHold[conversation] = reason
        CockpitOrchestrationLog.logger.notice("goal \(reason, privacy: .public) in \(project, privacy: .public)")
    }
}

extension CockpitClaudeGoals {
    /// Claude judged this goal met, or ended the one this process typed after it was seen set: it is
    /// done. An older goal met earlier says nothing about a new one not typed yet, and a goal typed
    /// during a turn shows as set only later: on 05.10. (1271) five tiles lost their stored goal four
    /// seconds after `/goal`, read as ended from the transcript that did not show it yet.
    static func isFinished(_ goal: String, transcript: ClaudeTranscript, conversation: UUID) -> Bool {
        guard transcript.hasGoalNotice, !transcript.hasActiveGoal, !transcript.isGoalPaused else { return false }
        // A cleared goal is ended for good, also after a restart lost the in-memory confirmation;
        // setting it again looped lead and stop hook (capcom 83C388, sixt D7BFD1, 17.10.2026).
        let typed = String(command(for: goal).dropFirst("/goal ".count))
        return transcript.achievedGoal.map { CockpitSessionInputs.sameGoal($0, goal) } == true
            || transcript.clearedGoal.map { CockpitSessionInputs.sameGoal($0, typed) } == true
            || (commandSent.contains(conversation) && confirmedGoal.contains(conversation))
    }
}
